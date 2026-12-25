defmodule Alternera.Intakes.IntakesTest do
  @moduledoc """
  Intake (spec 071) against the database: the shipped types, versions and
  pinning, drafts and submission, show-when rules, the status flow and who
  may move it, links, search and the system filter, and the history.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    {:ok, tenant: tenant, admin: admin}
  end

  defp member(tenant, role) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, role)
    %{user | current_tenant_id: tenant.id}
  end

  @fields [
    %{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true},
    %{
      "key" => "trigger",
      "label" => "Trigger",
      "type" => "single_choice",
      "required" => true,
      "options" => ["Event", "Schedule"]
    },
    %{
      "key" => "schedule",
      "label" => "Schedule",
      "type" => "short_text",
      "required" => true,
      "show_when" => %{"field" => "trigger", "values" => ["Schedule"]}
    },
    %{"key" => "providing_system", "label" => "Providing system", "type" => "system"}
  ]

  defp type!(ctx, fields \\ @fields) do
    {:ok, type} =
      Types.create(ctx.tenant.id, ctx.admin, %{key: "request", name: "Request"}, fields)

    type
  end

  defp start!(ctx, actor, type, answers \\ %{}) do
    {:ok, intake} = Submissions.start(ctx.tenant.id, actor, type.id, "Orders to ERP", answers)
    intake
  end

  defp reload!(ctx, intake) do
    {:ok, intake} = Submissions.get(ctx.tenant.id, ctx.admin, intake.id)
    intake
  end

  defp submitted!(ctx, actor, type) do
    intake = start!(ctx, actor, type, %{"purpose" => "Sync", "trigger" => "Event"})
    {:ok, intake} = Submissions.submit(intake, actor, %{})
    intake
  end

  describe "the shipped types" do
    test "a tenant with none gets its own copies of the three, once", ctx do
      assert {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)

      assert types |> Enum.map(& &1.default_key) |> Enum.sort() ==
               ["flow_change", "new_api_consumer", "new_integration"]

      assert Enum.all?(types, &(&1.current_version == 1))
      assert Types.ensure_defaults(ctx.tenant.id) == 0
    end

    test "editing a copy changes that tenant's copy only, and an archived copy stays archived",
         ctx do
      {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
      integration = Enum.find(types, &(&1.default_key == "new_integration"))
      {:ok, version} = Types.current_version(integration, ctx.admin)
      fields = Enum.reject(version.fields, &(&1["key"] in ["sponsor", "dependencies"]))

      fields =
        fields ++
          [
            %{
              "key" => "business_area",
              "label" => "Business area",
              "type" => "single_choice",
              "required" => true,
              "options" => ["Sales", "Finance"]
            }
          ]

      assert {:ok, integration, %{number: 2}} =
               Types.save(integration, ctx.admin, %{}, fields)

      other = TestHelpers.create_tenant()
      other_admin = member(other, "tenant_admin")
      {:ok, other_types} = Types.list(other.id, other_admin)
      other_integration = Enum.find(other_types, &(&1.default_key == "new_integration"))
      assert other_integration.current_version == 1

      {:ok, _} = Types.archive(integration, ctx.admin)
      assert Types.ensure_defaults(ctx.tenant.id) == 0
      {:ok, active} = Types.list(ctx.tenant.id, ctx.admin)
      refute Enum.any?(active, &(&1.default_key == "new_integration"))
    end

    test "a shipped type's intake submits with its required fields", ctx do
      {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
      change = Enum.find(types, &(&1.default_key == "flow_change"))
      pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})

      answers = %{
        "pipeline" => %{"id" => pipeline.id, "name" => "Orders"},
        "change_description" => "Add VAT",
        "reason" => "Law",
        "breaking" => "false",
        "environments" => ["Test"],
        "priority" => "High"
      }

      {:ok, intake} = Submissions.start(ctx.tenant.id, ctx.admin, change.id, "VAT", answers)
      assert {:ok, %{status: :submitted}} = Submissions.submit(intake, ctx.admin, %{})
    end
  end

  describe "types and versions" do
    test "a form with no fields cannot be published", ctx do
      assert {:error, error} =
               Types.create(ctx.tenant.id, ctx.admin, %{key: "empty", name: "Empty"}, [])

      assert Exception.message(error) =~ "at least one field"
    end

    test "a show-when rule must name an earlier choice field", ctx do
      fields = [
        %{"key" => "a", "label" => "A", "type" => "short_text"},
        %{
          "key" => "b",
          "label" => "B",
          "type" => "short_text",
          "show_when" => %{"field" => "a", "values" => ["x"]}
        }
      ]

      assert {:error, error} =
               Types.create(ctx.tenant.id, ctx.admin, %{key: "t", name: "T"}, fields)

      assert Exception.message(error) =~ "can only name a choice or yes/no field"
    end

    test "a save that changes nothing in the fields makes no version", ctx do
      type = type!(ctx)
      assert {:ok, type, nil} = Types.save(type, ctx.admin, %{name: "Renamed"}, @fields)
      assert type.name == "Renamed"
      assert type.current_version == 1
    end

    test "an intake keeps the version it was filled in against", ctx do
      type = type!(ctx)
      intake = submitted!(ctx, ctx.admin, type)

      {:ok, type, _} = Types.save(type, ctx.admin, %{}, tl(@fields))

      {:ok, type, _} =
        Types.save(
          type,
          ctx.admin,
          %{},
          @fields ++ [%{"key" => "x", "label" => "X", "type" => "date"}]
        )

      assert type.current_version == 3

      intake = reload!(ctx, intake)
      assert intake.intake_type_version.number == 1

      assert Enum.map(intake.intake_type_version.fields, & &1["key"]) ==
               Enum.map(@fields, & &1["key"])

      assert intake.answers == %{"purpose" => "Sync", "trigger" => "Event"}

      new = start!(ctx, ctx.admin, type)
      assert reload!(ctx, new).intake_type_version.number == 3
    end

    test "an archived type starts no intakes; existing ones stay readable", ctx do
      type = type!(ctx)
      intake = start!(ctx, ctx.admin, type)
      {:ok, type} = Types.archive(type, ctx.admin)

      assert {:error, error} = Submissions.start(ctx.tenant.id, ctx.admin, type.id, "New", %{})
      assert Exception.message(error) =~ "archived"
      assert %Intake{} = reload!(ctx, intake)
    end

    test "a copy has the fields under a new key", ctx do
      type = type!(ctx)
      assert {:ok, copy} = Types.copy(type, ctx.admin, %{key: "request-2", name: "Request 2"})
      {:ok, version} = Types.current_version(copy, ctx.admin)
      assert length(version.fields) == length(@fields)
    end

    test "a log_viewer reads types and cannot change them", ctx do
      type = type!(ctx)
      reader = member(ctx.tenant, "log_viewer")
      assert {:ok, [_ | _]} = Types.list(ctx.tenant.id, reader)

      assert {:error, %Ash.Error.Forbidden{}} =
               Types.save(type, reader, %{name: "X"}, nil)

      assert {:error, %Ash.Error.Forbidden{}} =
               Types.create(ctx.tenant.id, reader, %{key: "x", name: "X"}, @fields)
    end

    test "a developer changes a type and makes one", ctx do
      type = type!(ctx)
      developer = member(ctx.tenant, "developer")

      assert {:ok, %{name: "X"}, _version} = Types.save(type, developer, %{name: "X"}, nil)
      assert {:ok, _} = Types.create(ctx.tenant.id, developer, %{key: "x", name: "X"}, @fields)
    end
  end

  describe "drafts and submission" do
    test "a required field left empty refuses submit and is marked; the draft saves", ctx do
      type = type!(ctx)
      intake = start!(ctx, ctx.admin, type, %{"trigger" => "Event"})

      assert {:error, error} = Submissions.submit(intake, ctx.admin, %{})
      assert Submissions.field_errors(error) == %{"purpose" => "is required"}

      assert {:ok, saved} =
               Submissions.save(intake, ctx.admin, %{answers: %{"trigger" => "Event"}})

      assert saved.status == :draft
    end

    test "a field hidden by its rule is not required, and its answer is dropped on submit", ctx do
      type = type!(ctx)

      intake =
        start!(ctx, ctx.admin, type, %{
          "purpose" => "Sync",
          "trigger" => "Event",
          "schedule" => "nightly"
        })

      assert {:ok, submitted} = Submissions.submit(intake, ctx.admin, %{})
      refute Map.has_key?(submitted.answers, "schedule")

      other = start!(ctx, ctx.admin, type, %{"purpose" => "Sync", "trigger" => "Schedule"})
      assert {:error, error} = Submissions.submit(other, ctx.admin, %{})
      assert Submissions.field_errors(error) == %{"schedule" => "is required"}
    end

    test "a stale save is refused", ctx do
      type = type!(ctx)
      intake = start!(ctx, ctx.admin, type)
      read_at = intake.updated_at
      {:ok, _} = Submissions.save(intake, ctx.admin, %{answers: %{"purpose" => "One"}}, read_at)

      assert {:error, error} =
               Submissions.save(intake, ctx.admin, %{answers: %{"purpose" => "Two"}}, read_at)

      assert Submissions.stale?(error)
      assert Exception.message(error) =~ "changed since you opened it"
    end
  end

  describe "roles" do
    test "a log viewer starts, saves and submits their own intake", ctx do
      type = type!(ctx)
      viewer = member(ctx.tenant, "log_viewer")
      intake = start!(ctx, viewer, type, %{"purpose" => "Sync"})
      assert intake.requester_id == viewer.id

      assert {:ok, intake} =
               Submissions.save(intake, viewer, %{
                 answers: %{"purpose" => "Sync", "trigger" => "Event"}
               })

      assert {:ok, %{status: :submitted}} = Submissions.submit(intake, viewer, %{})
    end

    test "a log viewer cannot edit or submit someone else's intake", ctx do
      type = type!(ctx)
      viewer = member(ctx.tenant, "log_viewer")
      intake = start!(ctx, ctx.admin, type, %{"purpose" => "Sync", "trigger" => "Event"})

      assert {:error, %Ash.Error.Forbidden{}} =
               Submissions.save(intake, viewer, %{answers: %{"purpose" => "Mine"}})

      assert {:error, %Ash.Error.Forbidden{}} = Submissions.submit(intake, viewer, %{})
      assert {:ok, [_]} = Submissions.list(ctx.tenant.id, viewer)
    end

    test "a log_viewer cannot move, assign or decline even their own intake", ctx do
      type = type!(ctx)
      user = member(ctx.tenant, "log_viewer")
      intake = submitted!(ctx, user, type)

      assert {:error, %Ash.Error.Forbidden{}} = Submissions.transition(intake, user, :approved)
      assert {:error, %Ash.Error.Forbidden{}} = Submissions.assign(intake, user, user.id)
    end

    test "a developer edits, assigns, moves and deletes someone else's intake", ctx do
      type = type!(ctx)
      developer = member(ctx.tenant, "developer")
      intake = submitted!(ctx, ctx.admin, type)

      assert {:ok, intake} = Submissions.assign(intake, developer, developer.id)
      assert {:ok, intake} = Submissions.transition(intake, developer, :approved)
      assert intake.status == :approved
      assert :ok = Submissions.delete(intake, developer)
    end

    test "a developer edits another user's draft", ctx do
      type = type!(ctx)
      developer = member(ctx.tenant, "developer")
      intake = start!(ctx, ctx.admin, type)
      assert {:ok, _} = Submissions.save(intake, developer, %{title: "Clearer title"})
    end

    test "a tenant admin edits another user's draft", ctx do
      type = type!(ctx)
      viewer = member(ctx.tenant, "log_viewer")
      intake = start!(ctx, viewer, type)
      assert {:ok, _} = Submissions.save(intake, ctx.admin, %{title: "Clearer title"})
    end

    test "a key below tenant admin is held to its role even for a tenant admin", ctx do
      type = type!(ctx)
      other = start!(ctx, ctx.admin, type)
      actor = TestHelpers.with_api_key(ctx.admin, :log_viewer)

      assert {:ok, _} = Submissions.save(other, actor, %{title: "Own intake"})

      viewer = member(ctx.tenant, "log_viewer")
      theirs = start!(ctx, viewer, type)

      assert {:error, %Ash.Error.Forbidden{}} =
               Submissions.save(theirs, actor, %{title: "Not mine"})

      submitted = submitted!(ctx, ctx.admin, type)

      assert {:error, %Ash.Error.Forbidden{}} =
               Submissions.transition(submitted, actor, :declined)
    end

    test "a user of another tenant reads nothing", ctx do
      type = type!(ctx)
      _intake = start!(ctx, ctx.admin, type)
      stranger = member(TestHelpers.create_tenant(), "tenant_admin")
      assert {:ok, []} = Submissions.list(ctx.tenant.id, stranger)
    end
  end

  describe "the status flow" do
    test "approved, in progress, built as of its version, all in the history", ctx do
      type = type!(ctx)
      viewer = member(ctx.tenant, "log_viewer")
      intake = submitted!(ctx, viewer, type)
      assert intake.version == 1

      {:ok, intake} = Submissions.transition(intake, ctx.admin, :approved)

      # After the first submit the answers change through its history, never directly.
      assert {:error, error} = Submissions.save(intake, ctx.admin, %{title: "Late"})
      assert Exception.message(error) =~ "kept in its history"

      {:ok, intake} = Submissions.transition(intake, ctx.admin, :in_progress)
      {:ok, intake} = Submissions.assign(intake, ctx.admin, ctx.admin.id)
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :built)
      assert intake.status == :built
      assert intake.built_version == 1

      intake = reload!(ctx, intake)

      assert Enum.map(intake.events, & &1.kind) == [
               :created,
               :status,
               :status,
               :status,
               :assigned,
               :status
             ]
    end

    test "a move the flow has not is refused", ctx do
      type = type!(ctx)
      intake = start!(ctx, ctx.admin, type)
      assert {:error, error} = Submissions.transition(intake, ctx.admin, :built)
      assert Exception.message(error) =~ "cannot move from Draft to Built"
    end
  end

  describe "links, search and systems" do
    test "a link keeps the object's name when the object is gone", ctx do
      type = type!(ctx)
      intake = submitted!(ctx, ctx.admin, type)
      pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})

      assert {:ok, link} = Submissions.link(intake, ctx.admin, :pipeline, pipeline.id)
      assert link.target_name == "Orders"

      assert {:ok, [%{id: id}]} =
               Submissions.linked_to(ctx.tenant.id, ctx.admin, :pipeline, pipeline.id)

      assert id == intake.id

      Ash.destroy!(pipeline, authorize?: false, tenant: ctx.tenant.id)

      [resolved] = ctx |> reload!(intake) |> Submissions.resolve_links()
      refute resolved.exists?
      assert resolved.name == "Orders"
    end

    test "a log viewer cannot link", ctx do
      type = type!(ctx)
      intake = submitted!(ctx, ctx.admin, type)
      viewer = member(ctx.tenant, "log_viewer")
      other = start!(ctx, ctx.admin, type)

      assert {:error, %Ash.Error.Forbidden{}} =
               Submissions.link(intake, viewer, :intake, other.id)
    end

    test "search covers title and answers; the system filter finds intakes naming it", ctx do
      type = type!(ctx)

      {:ok, erp} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"})

      one =
        start!(ctx, ctx.admin, type, %{
          "purpose" => "Invoices to the ledger",
          "providing_system" => %{"id" => erp.id, "name" => "ERP"}
        })

      _two = start!(ctx, ctx.admin, type, %{"purpose" => "Stock levels"})

      assert {:ok, [%{id: id}]} = Submissions.list(ctx.tenant.id, ctx.admin, %{search: "LEDGER"})
      assert id == one.id
      assert {:ok, [_, _]} = Submissions.list(ctx.tenant.id, ctx.admin, %{search: "orders to"})
      assert {:ok, []} = Submissions.list(ctx.tenant.id, ctx.admin, %{search: "100%"})
      assert {:ok, [%{id: ^id}]} = Submissions.for_system(ctx.tenant.id, ctx.admin, erp.id)

      :ok = Systems.delete(erp, ctx.admin)
      intake = reload!(ctx, one)

      assert Submissions.removed_references(
               intake.intake_type_version.fields,
               intake.answers,
               ctx.tenant.id
             ) ==
               %{"providing_system" => true}

      assert intake.answers["providing_system"]["name"] == "ERP"
    end

    test "a removed choice option is kept in earlier answers", ctx do
      type = type!(ctx)
      intake = submitted!(ctx, ctx.admin, type)

      fields =
        Enum.map(@fields, fn
          %{"key" => "trigger"} = f -> Map.put(f, "options", ["Schedule"])
          f -> f
        end)

      {:ok, _type, _} = Types.save(type, ctx.admin, %{}, fields)
      assert reload!(ctx, intake).answers["trigger"] == "Event"
    end
  end
end
