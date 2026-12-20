defmodule Alternera.Intakes.VersionsTest do
  @moduledoc """
  A request that keeps changing (`Intakes.Versions`) against the database:
  the first submit is version 1; after it a change gathers in the one draft
  change, which only the request's editors see, and saving it makes the
  next version with who, why and before/after; a change to what decides
  asks the deciders again and holds back a release built against it; a
  coming change waits for its day; the builder gets a task when a saved
  version is not built; a suggestion on a message saves a version with
  the message as its source; a draft change left alone for two weeks
  waits on its starter.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Swoosh.TestAssertions

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.{Intake, IntakeDraftChange, Owners, ReleaseGate, Submissions}
  alias Alternera.Intakes.{Types, Versions}
  alias Alternera.Landscape.{People, Systems}
  alias Alternera.Licensing
  alias Alternera.PipelineFactory
  alias Alternera.Repo
  alias Alternera.SystemSettings
  alias Alternera.Work.{Tasks, Waiting}

  @fields [
    %{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true},
    %{"key" => "often", "label" => "How often", "type" => "short_text"},
    %{"key" => "address", "label" => "ERP address", "type" => "short_text"}
  ]

  setup do
    Licensing.put_test_override(:features, %{people_mail: true})

    SystemSettings.put_test_override(:email, %{
      enabled: true,
      sender_name: "Alternera",
      sender_address: "alternera@example.com"
    })

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      SystemSettings.delete_test_override(:email)
    end)

    tenant = create_tenant()
    admin = member(tenant, "tenant_admin", "Tom Baker")
    anna = member(tenant, "test_admin", "Anna Reed")
    lee = member(tenant, "test_admin", "Lee Park")

    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})

    {:ok, sam} =
      People.create(tenant.id, admin, %{name: "Sam Cole", email: "sam.cole@example.com"})

    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, sam} = People.get(tenant.id, admin, sam.id)

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "stock", name: "Stock"}, @fields)

    {:ok, intake} =
      Submissions.start(tenant.id, anna, type.id, "Stock levels every 5 minutes", %{
        "purpose" => "Customers order things that are gone",
        "often" => "Every 5 minutes"
      })

    {:ok, intake} =
      Submissions.save(intake, anna, %{
        systems: [%{"id" => erp.id, "role" => "sends"}],
        data_rows: [%{"what" => "Stock per article", "from" => "ERP", "to" => "Web shop"}]
      })

    {:ok, intake} = Submissions.submit(intake, anna, %{})
    {:ok, intake} = Submissions.assign(intake, admin, admin.id)
    drain()

    %{
      tenant: tenant,
      admin: admin,
      anna: anna,
      lee: lee,
      erp: erp,
      sam: sam,
      type: type,
      intake: reload(tenant, admin, intake.id)
    }
  end

  defp member(tenant, role, name) do
    user = create_user(%{name: name})
    create_membership(user, tenant, role)
    %{user | current_tenant_id: tenant.id}
  end

  defp reload(tenant, actor, id) do
    {:ok, intake} = Submissions.get(tenant.id, actor, id)
    intake
  end

  defp reload(ctx), do: reload(ctx.tenant, ctx.admin, ctx.intake.id)

  defp drain do
    receive do
      {:email, _} -> drain()
    after
      0 -> :ok
    end
  end

  defp yes!(ctx, intake, version) do
    yes = %{
      "by" => "Sam Cole",
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "version" => version
    }

    {:ok, intake} = Submissions.plan(intake, ctx.admin, %{yeses: %{ctx.erp.id => yes}})
    intake
  end

  describe "the first submit" do
    test "is version 1, recorded as Submitted, and the answers are not written directly after it",
         ctx do
      assert ctx.intake.version == 1
      assert ctx.intake.decision_version == 1
      assert {:ok, %{saved: [first], coming: []}} = Versions.list(ctx.intake, ctx.admin)
      assert %{number: 1, why: "Submitted", state: :saved} = first

      assert {:error, error} =
               Submissions.save(ctx.intake, ctx.anna, %{answers: %{"often" => "Hourly"}})

      assert inspect(error) =~ "draft change"
    end

    test "a guest's request, created submitted, is version 1 too", ctx do
      intake =
        Ash.create!(
          Intake,
          %{
            title: "Refunds",
            intake_type_id: ctx.type.id,
            source_text: "Please",
            requester_id: ctx.anna.id,
            systems: []
          },
          action: :ask,
          actor: Alternera.SystemActor.new(),
          tenant: ctx.tenant.id
        )

      assert intake.version == 1
      assert {:ok, %{number: 1}} = Versions.version(intake, 1)
    end
  end

  describe "the draft change" do
    test "gathers changes from every editor, named on each, and only editors read it", ctx do
      assert {:ok, _draft} = Versions.put(ctx.intake, ctx.admin, %{"often" => "Every 2 minutes"})
      assert {:ok, draft} = Versions.put(ctx.intake, ctx.anna, %{"address" => "GET /v2/stock"})

      assert draft.values == %{"often" => "Every 2 minutes", "address" => "GET /v2/stock"}
      assert draft.marks["often"]["by"] == "Tom Baker"
      assert draft.marks["address"]["by"] == "Anna Reed"

      # The saved version is what everyone else reads.
      intake = reload(ctx)
      assert intake.answers["often"] == "Every 5 minutes"
      assert Versions.view(intake, draft).answers["often"] == "Every 2 minutes"

      # Lee is a member who neither asked nor builds: no draft for them.
      assert {:ok, nil} = Versions.draft(intake, ctx.lee)
      assert {:error, _} = Versions.put(intake, ctx.lee, %{"often" => "Hourly"})
    end

    test "a value put back leaves it; Undo takes one out; an emptied draft is gone", ctx do
      {:ok, _} = Versions.put(ctx.intake, ctx.admin, %{"often" => "Hourly", "address" => "x"})
      {:ok, draft} = Versions.put(ctx.intake, ctx.admin, %{"often" => "Every 5 minutes"})
      assert Map.keys(draft.values) == ["address"]

      assert {:ok, nil} = Versions.undo(ctx.intake, ctx.admin, "address")
      assert {:ok, nil} = Versions.draft(ctx.intake, ctx.admin)
    end

    test "thrown away, nothing changes", ctx do
      {:ok, _} = Versions.put(ctx.intake, ctx.admin, %{"often" => "Hourly"})
      assert :ok = Versions.discard(ctx.intake, ctx.admin)
      assert {:ok, nil} = Versions.draft(ctx.intake, ctx.admin)
      assert reload(ctx).version == 1
    end
  end

  describe "saving a version" do
    test "makes the next version with why, who and before and after, and the draft is gone",
         ctx do
      {:ok, _} = Versions.put(ctx.intake, ctx.admin, %{"often" => "Every 2 minutes"})

      assert {:error, "say why it changed"} = Versions.save(ctx.intake, ctx.admin, why: " ")

      assert {:ok, %{version: version, intake: intake}} =
               Versions.save(ctx.intake, ctx.admin, why: "Anna asked on the call")

      assert intake.version == 2
      assert intake.answers["often"] == "Every 2 minutes"

      assert %{
               number: 2,
               why: "Anna asked on the call",
               author_name: "Tom Baker",
               decision_keys: [],
               changes: %{
                 "often" => %{"from" => "Every 5 minutes", "to" => "Every 2 minutes"}
               }
             } = version

      assert {:ok, nil} = Versions.draft(intake, ctx.admin)
      # A change to something that does not decide keeps the decision.
      assert intake.decision_version == 1
    end

    test "nothing to save is refused", ctx do
      assert {:error, "there is no draft change to save"} =
               Versions.save(ctx.intake, ctx.admin, why: "x")

      assert {:error, "nothing in it differs from the saved version"} =
               Versions.save_changes(ctx.intake, ctx.admin, %{"often" => "Every 5 minutes"},
                 why: "x"
               )
    end

    test "two versions compare as the values before the first and after the second", ctx do
      {:ok, %{intake: intake}} =
        Versions.save_changes(ctx.intake, ctx.admin, %{"often" => "Hourly"}, why: "a")

      {:ok, %{intake: intake}} =
        Versions.save_changes(intake, ctx.admin, %{"often" => "Daily", "address" => "/v2"},
          why: "b"
        )

      {:ok, %{saved: saved}} = Versions.list(intake, ctx.admin)

      assert Versions.between(saved, 1, 3) == %{
               "often" => %{"from" => "Every 5 minutes", "to" => "Daily"},
               "address" => %{"from" => nil, "to" => "/v2"}
             }
    end
  end

  describe "a change to what decides" do
    test "asks the decider again: the earlier yes stops counting, and they are mailed", ctx do
      intake = yes!(ctx, ctx.intake, 1)
      assert {:ok, [%{yes: %{}}]} = Owners.asks(intake)

      rows = intake.data_rows ++ [%{"what" => "Purchase price", "sensitivity" => "Confidential"}]

      {:ok, %{intake: intake, version: version}} =
        Versions.save_changes(intake, ctx.admin, %{"_data_rows" => rows},
          why: "The shop hides articles sold at a loss"
        )

      assert version.decision_keys == ["_data_rows"]
      assert intake.decision_version == 2
      assert {:ok, [%{yes: nil, earlier: %{"version" => 1}}]} = Owners.asks(intake)
      assert_email_sent(subject: "Waiting for your yes again: Stock levels every 5 minutes")

      items = Waiting.on(ctx.tenant.id, ctx.admin, [ctx.sam])
      assert [%{kind: :yes}] = Map.get(items, ctx.sam.id)

      # A yes to the new version counts again.
      intake = yes!(ctx, intake, 2)
      assert {:ok, [%{yes: %{"version" => 2}}]} = Owners.asks(intake)
    end

    test "the type says what decides: a marked question asks again, the data no longer", ctx do
      {:ok, _type, version} =
        Types.save(ctx.type, ctx.admin, %{decision_keys: ["address"]}, nil)

      assert version.decision_keys == ["address"]

      {:ok, intake} =
        Submissions.start(ctx.tenant.id, ctx.anna, ctx.type.id, "Another", %{"purpose" => "x"})

      {:ok, intake} = Submissions.submit(intake, ctx.anna, %{})
      intake = reload(ctx.tenant, ctx.admin, intake.id)

      {:ok, %{intake: intake}} =
        Versions.save_changes(intake, ctx.admin, %{"_data_rows" => [%{"what" => "a"}]}, why: "a")

      assert intake.decision_version == 1

      {:ok, %{intake: intake}} =
        Versions.save_changes(intake, ctx.admin, %{"address" => "/v2"}, why: "b")

      assert intake.decision_version == 3
    end

    test "a release built against a version waiting for a yes is held back", ctx do
      intake = yes!(ctx, ctx.intake, 1)
      pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Stock sync"})
      {:ok, link} = Submissions.link(intake, ctx.admin, :pipeline, pipeline.id)
      assert link.built_version == 1
      assert :ok = ReleaseGate.check(ctx.tenant.id, [pipeline.id])

      {:ok, %{intake: intake}} =
        Versions.save_changes(intake, ctx.admin, %{"_data_rows" => []}, why: "No data")

      # Still built against version 1, which had its yes: it may go out.
      assert :ok = ReleaseGate.check(ctx.tenant.id, [pipeline.id])

      {:ok, _} = Submissions.built_against(link, intake, ctx.admin, 2)

      assert {:error, {:waits_for_yes, [%{version: 2, title: "Stock levels every 5 minutes"}]}} =
               ReleaseGate.check(ctx.tenant.id, [pipeline.id])

      yes!(ctx, reload(ctx), 2)
      assert :ok = ReleaseGate.check(ctx.tenant.id, [pipeline.id])
    end
  end

  describe "built, then changed" do
    setup ctx do
      pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Stock sync"})
      {:ok, link} = Submissions.link(ctx.intake, ctx.admin, :pipeline, pipeline.id)
      intake = yes!(ctx, ctx.intake, 1)
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :approved)
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :in_progress)
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :built, "Runs now")
      %{intake: reload(ctx.tenant, ctx.admin, intake.id), link: link}
    end

    test "is built as of its version, and a saved version gives the builder one task", ctx do
      assert ctx.intake.status == :built
      assert ctx.intake.built_version == 1

      {:ok, %{intake: intake}} =
        Versions.save_changes(ctx.intake, ctx.admin, %{"often" => "Hourly"}, why: "a")

      {:ok, %{intake: intake}} =
        Versions.save_changes(intake, ctx.admin, %{"often" => "Daily"}, why: "b")

      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: intake.id})
      assert [task] = Enum.filter(tasks, &is_integer(&1.request_version))
      assert task.request_version == 3
      assert task.title == "Bring Stock sync up to version 3"
      assert task.state != :done

      {:ok, _} = Submissions.built_against(ctx.link, intake, ctx.admin, 3)
      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: intake.id})
      assert Enum.find(tasks, &(&1.id == task.id)).state == :done
    end

    test "a coming change waits for its day, gives the builder a task ahead, then is a version",
         ctx do
      today = Date.utc_today()
      day = Date.add(today, 30)

      assert {:ok, %{coming: coming}} =
               Versions.save_changes(ctx.intake, ctx.admin, %{"address" => "GET /v2/stock"},
                 why: "The ERP moves stock to a new address",
                 starts_on: day
               )

      assert coming.state == :coming and is_nil(coming.number)
      assert reload(ctx).version == 1
      assert {:ok, %{coming: [_]}} = Versions.list(ctx.intake, ctx.admin)

      # Two weeks before its day the builder gets a task for it.
      assert Versions.apply_due(Date.add(day, -20)) == 0
      assert Versions.apply_due(Date.add(day, -10)) == 0
      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.intake.id})
      assert Enum.any?(tasks, &(&1.request_change_id == coming.id and &1.due_on == day))

      assert Versions.apply_due(day) == 1
      intake = reload(ctx)
      assert intake.version == 2
      assert intake.answers["address"] == "GET /v2/stock"

      assert {:ok, %{coming: [], saved: [%{number: 2, why: "The ERP moves" <> _} | _]}} =
               Versions.list(intake, ctx.admin)
    end

    test "a coming change holds only the values that differ from the saved version", ctx do
      saved = Versions.value(ctx.intake, "often")

      assert {:ok, %{coming: coming}} =
               Versions.save_changes(
                 ctx.intake,
                 ctx.admin,
                 %{"often" => saved, "address" => "GET /v4/stock"},
                 why: "Only the address moves",
                 starts_on: Date.add(Date.utc_today(), 3)
               )

      assert Map.keys(coming.changes) == ["address"]
    end

    test "a coming change moved to today is a version now; one withdrawn never is", ctx do
      {:ok, %{coming: coming}} =
        Versions.save_changes(ctx.intake, ctx.admin, %{"often" => "Hourly"},
          why: "a",
          starts_on: Date.add(Date.utc_today(), 5)
        )

      {:ok, %{coming: other}} =
        Versions.save_changes(ctx.intake, ctx.admin, %{"address" => "/v3"},
          why: "b",
          starts_on: Date.add(Date.utc_today(), 9)
        )

      assert :ok = Versions.withdraw(other, ctx.intake, ctx.admin)
      assert {:ok, _} = Versions.reschedule(coming, ctx.intake, ctx.admin, Date.utc_today())
      intake = reload(ctx)
      assert intake.version == 2
      assert {:ok, %{coming: []}} = Versions.list(intake, ctx.admin)
    end
  end

  describe "a suggestion on a message" do
    setup ctx do
      {:ok, message} =
        Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.intake.id}, %{
          kind: :mail,
          author_name: "ERP team",
          body: "From 1 March, stock is read from /v2/stock."
        })

      %{message: message}
    end

    test "accepted, it is the next version with the message as its source", ctx do
      {:ok, message} =
        Threads.suggest(ctx.message, ctx.admin, [
          %{answer: "address", value: "GET /v2/stock", reason: "The ERP team's mail"}
        ])

      [%{"id" => id}] = message.suggestions
      assert {:ok, message} = Threads.apply_suggestion(message, ctx.admin, id)
      assert [%{"state" => "applied"}] = message.suggestions

      intake = reload(ctx)
      assert intake.version == 2
      assert intake.answer_sources["address"] == message.id
      {:ok, version} = Versions.version(intake, 2)
      assert version.why == "The ERP team's mail"
      assert %{"kind" => "message", "message_id" => _} = version.source
    end

    test "with a day ahead it is a coming change; Change it first puts it in the draft", ctx do
      day = Date.add(Date.utc_today(), 40)

      {:ok, message} =
        Threads.suggest(ctx.message, ctx.admin, [
          %{answer: "address", value: "GET /v2/stock", starts_on: Date.to_iso8601(day)},
          %{answer: "often", value: "Hourly"}
        ])

      [first, second] = message.suggestions
      assert first["starts_on"] == Date.to_iso8601(day)
      {:ok, message} = Threads.apply_suggestion(message, ctx.admin, first["id"])
      assert {:ok, %{coming: [%{starts_on: ^day}]}} = Versions.list(reload(ctx), ctx.admin)

      {:ok, _message} = Threads.apply_suggestion(message, ctx.admin, second["id"], first: true)
      assert {:ok, %{values: %{"often" => "Hourly"}}} = Versions.draft(reload(ctx), ctx.admin)
      assert reload(ctx).version == 1
    end
  end

  test "a draft change left alone for two weeks waits on whoever started it", ctx do
    {:ok, draft} = Versions.put(ctx.intake, ctx.admin, %{"often" => "Hourly"})
    assert Versions.stale_drafts(ctx.tenant.id, ctx.admin, ctx.admin.id) == MapSet.new()

    old = DateTime.add(DateTime.utc_now(), -15, :day)

    {1, _} =
      Repo.update_all(
        from(d in "intake_draft_changes",
          where: d.id == type(^draft.id, :binary_id),
          update: [set: [updated_at: ^old]]
        ),
        []
      )

    assert Versions.stale_drafts(ctx.tenant.id, ctx.admin, ctx.admin.id) ==
             MapSet.new([ctx.intake.id])

    assert {:ok, %IntakeDraftChange{}} = Versions.draft(ctx.intake, ctx.admin)
  end
end
