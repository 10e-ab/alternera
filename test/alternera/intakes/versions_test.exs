defmodule Alternera.Intakes.VersionsTest do
  @moduledoc """
  A request that keeps changing (`Intakes.Versions`) against the database:
  the first submit is revision 1; after it every change is written at
  once with who and before/after, one person's changes close together
  folded into one revision until something happens to the request; a
  change to what decides asks the deciders again and holds back a release
  built against it; a coming change waits for its day; a build stamps a
  version number and a change after it gives the builder a task; a
  suggestion on a message is written with the message as its source.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Swoosh.TestAssertions

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.{Intake, Owners, ReleaseGate, Submissions}
  alias Alternera.Intakes.{Types, Versions}
  alias Alternera.Landscape.{People, Systems}
  alias Alternera.Licensing
  alias Alternera.PipelineFactory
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
    anna = member(tenant, "developer", "Anna Reed")
    # A member who is neither an admin nor a developer: one who only reads
    # the requests of others.
    lee = member(tenant, "log_viewer", "Lee Park")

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

      assert inspect(error) =~ "kept in its history"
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

  describe "writing a change" do
    test "is written at once with who and before and after; the decision stays", ctx do
      assert {:ok, %{version: version, intake: intake}} =
               Versions.write(ctx.intake, ctx.admin, %{"often" => "Every 2 minutes"})

      assert intake.version == 2
      assert intake.answers["often"] == "Every 2 minutes"

      assert %{
               number: 2,
               why: nil,
               author_name: "Tom Baker",
               decision_keys: [],
               source: %{"kind" => "person"},
               changes: %{
                 "often" => %{"from" => "Every 5 minutes", "to" => "Every 2 minutes"}
               }
             } = version

      assert intake.decision_version == 1
    end

    test "nothing that differs writes nothing; a member who neither asked nor builds is refused",
         ctx do
      assert {:ok, %{version: nil}} =
               Versions.write(ctx.intake, ctx.admin, %{"often" => "Every 5 minutes"})

      assert reload(ctx).version == 1
      assert {:error, _} = Versions.write(ctx.intake, ctx.lee, %{"often" => "Hourly"})
    end

    test "one person's changes close together are one revision; a value put back leaves it",
         ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})

      {:ok, %{intake: intake, version: version}} =
        Versions.write(intake, ctx.admin, %{"often" => "Daily", "address" => "/v2"})

      assert intake.version == 2
      assert %{"from" => "Every 5 minutes", "to" => "Daily"} = version.changes["often"]

      {:ok, %{intake: intake, version: version}} =
        Versions.write(intake, ctx.admin, %{"often" => "Every 5 minutes"})

      assert intake.version == 2
      assert Map.keys(version.changes) == ["address"]
    end

    test "undo reverses one change and keeps the later ones; a later edit of its answer refuses it",
         ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.anna, %{"address" => "/v2"})
      assert intake.version == 3

      # Version 2 (how often) is undone; version 3 (the address) stays.
      {:ok, %{intake: intake, version: undo}} = Versions.undo(intake, ctx.admin, 2)
      assert intake.answers["often"] == "Every 5 minutes"
      assert intake.answers["address"] == "/v2"
      assert undo.source == %{"kind" => "undo", "version" => 2}

      # The address changed again after version 3 was saved: no undo of 3.
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.anna, %{"address" => "/v3"})
      assert {:error, {:changed_since, ["address"]}} = Versions.undo(intake, ctx.admin, 3)
      assert reload(ctx).answers["address"] == "/v3"
    end

    test "a folded change keeps its steps, and one step is undone alone", ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})

      {:ok, %{intake: intake, version: version}} =
        Versions.write(intake, ctx.admin, %{"address" => "/v2"})

      assert intake.version == 2

      assert [%{"changes" => %{"often" => _}}, %{"changes" => %{"address" => _}}] =
               Versions.steps(version)

      {:ok, %{intake: intake}} = Versions.undo_step(intake, ctx.anna, 2, 0)
      assert intake.answers["often"] == "Every 5 minutes"
      assert intake.answers["address"] == "/v2"
    end

    test "two undos close together are two versions, each with its own source", ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.anna, %{"address" => "/v2"})

      {:ok, %{intake: intake, version: first}} = Versions.undo(intake, ctx.admin, 2)
      {:ok, %{intake: intake, version: second}} = Versions.undo(intake, ctx.admin, 3)

      assert first.number == 4 and second.number == 5
      assert second.source == %{"kind" => "undo", "version" => 3}
      assert intake.version == 5
    end

    test "restore puts every later change back as one new version", ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.anna, %{"address" => "/v2"})
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.admin, %{"often" => "Daily"})
      assert intake.version == 4

      {:ok, %{intake: intake, version: back}} = Versions.restore(intake, ctx.anna, 2)
      assert intake.answers["often"] == "Hourly"
      assert intake.answers["address"] in [nil, ""]
      assert back.source == %{"kind" => "restore", "version" => 2}
      assert intake.version == 5
    end

    test "another person, a move of its status or a yes start a new revision", ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.anna, %{"often" => "Daily"})
      assert intake.version == 3

      intake = yes!(ctx, intake, 3)
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.anna, %{"address" => "/v2"})
      assert intake.version == 4

      {:ok, intake} = Submissions.transition(intake, ctx.admin, :approved)
      {:ok, %{intake: intake}} = Versions.write(intake, ctx.anna, %{"address" => "/v3"})
      assert intake.version == 5
    end

    test "after a quiet half hour the next change is a revision of its own", ctx do
      {:ok, %{intake: intake, version: version}} =
        Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})

      old = DateTime.add(DateTime.utc_now(), -(Versions.group_minutes() + 1), :minute)
      {:ok, _} = Ash.update(version, %{applied_at: old}, authorize?: false)

      {:ok, %{intake: intake}} = Versions.write(intake, ctx.admin, %{"often" => "Daily"})
      assert intake.version == 3
    end

    test "two revisions compare as the values before the first and after the second", ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})

      {:ok, %{intake: intake}} =
        Versions.write(intake, ctx.anna, %{"often" => "Daily", "address" => "/v2"})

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
        Versions.write(intake, ctx.admin, %{"_data_rows" => rows},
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
        Versions.write(intake, ctx.admin, %{"_data_rows" => [%{"what" => "a"}]}, why: "a")

      assert intake.decision_version == 1

      # The same person moments later: folded into the same revision, which
      # now asks again.
      {:ok, %{intake: intake}} =
        Versions.write(intake, ctx.admin, %{"address" => "/v2"}, why: "b")

      assert intake.version == 2
      assert intake.decision_version == 2
    end

    test "a release built against a version waiting for a yes is held back", ctx do
      intake = yes!(ctx, ctx.intake, 1)
      pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Stock sync"})
      {:ok, link} = Submissions.link(intake, ctx.admin, :pipeline, pipeline.id)
      assert link.built_version == 1
      assert :ok = ReleaseGate.check(ctx.tenant.id, [pipeline.id])

      {:ok, %{intake: intake}} =
        Versions.write(intake, ctx.admin, %{"_data_rows" => []}, why: "No data")

      # Still built against version 1, which had its yes: it may go out.
      assert :ok = ReleaseGate.check(ctx.tenant.id, [pipeline.id])

      {:ok, _} = Submissions.built_against(link, intake, ctx.admin, 2)

      assert {:error, {:waits_for_yes, [%{version: 2, title: "Stock levels every 5 minutes"}]}} =
               ReleaseGate.check(ctx.tenant.id, [pipeline.id])

      yes!(ctx, reload(ctx), 2)
      assert :ok = ReleaseGate.check(ctx.tenant.id, [pipeline.id])
    end
  end

  describe "changed while it is built for the first time" do
    test "nothing was built yet, so no task asks to bring it up to date", ctx do
      intake = yes!(ctx, ctx.intake, 1)
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :approved)
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :in_progress)
      pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "First"})
      {:ok, _link} = Submissions.link(intake, ctx.admin, :pipeline, pipeline.id)
      refute Versions.built_something?(intake)

      {:ok, %{intake: intake}} = Versions.write(intake, ctx.admin, %{"often" => "Hourly"})
      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: intake.id})
      assert Enum.filter(tasks, &is_integer(&1.request_version)) == []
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

    test "a build stamps version 1, and a change after it gives the builder one task", ctx do
      assert ctx.intake.status == :built
      assert ctx.intake.built_version == 1
      assert ctx.intake.build_number == 1

      {:ok, %{intake: intake}} =
        Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})

      {:ok, %{intake: intake}} =
        Versions.write(intake, ctx.anna, %{"often" => "Daily"})

      assert intake.version == 3
      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: intake.id})
      assert [task] = Enum.filter(tasks, &is_integer(&1.request_version))
      assert task.request_version == 3
      assert task.title == "Bring Stock sync up to date"
      assert task.notes =~ "after version 1 was built"
      assert task.state != :done

      {:ok, _} = Submissions.built_against(ctx.link, intake, ctx.admin, 3)
      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: intake.id})
      assert Enum.find(tasks, &(&1.id == task.id)).state == :done
    end

    test "with no builder the task goes to whoever marked it built; done, it brings the links up",
         ctx do
      {:ok, intake} = Submissions.assign(ctx.intake, ctx.admin, nil)
      assert is_nil(intake.assignee_id)

      {:ok, %{intake: intake}} = Versions.write(intake, ctx.admin, %{"often" => "Hourly"})

      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: intake.id})
      assert [task] = Enum.filter(tasks, &is_integer(&1.request_version))
      assert task.assignee_user_id == ctx.admin.id

      # Finished by hand, not by marking each object: the objects follow.
      {:ok, _task} = Tasks.set_state(task, ctx.admin, :done)
      intake = reload(ctx.tenant, ctx.admin, intake.id)
      assert [%{built_version: version}] = intake.links
      assert version == task.request_version
    end

    test "with the builder gone from the tenant the task is made all the same, for nobody", ctx do
      {:ok, intake} = Submissions.assign(ctx.intake, ctx.admin, ctx.anna.id)

      Alternera.Accounts.UserTenantMembership
      |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
      |> Enum.filter(&(&1.user_id == ctx.anna.id))
      |> Enum.each(&Ash.destroy!(&1, authorize?: false))

      {:ok, %{intake: intake}} = Versions.write(intake, ctx.admin, %{"often" => "Hourly"})
      {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: intake.id})
      assert [task] = Enum.filter(tasks, &is_integer(&1.request_version))
      assert task.assignee_user_id == nil
    end

    test "built again, it is version 2", ctx do
      {:ok, %{intake: intake}} = Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"})
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :in_progress)
      {:ok, intake} = Submissions.transition(intake, ctx.admin, :built, "Again")
      intake = reload(ctx.tenant, ctx.admin, intake.id)
      assert intake.build_number == 2
      assert intake.built_version == intake.version
    end

    test "a coming change waits while Requests is off, and is a version once it is on", ctx do
      day = Date.add(Date.utc_today(), 5)

      {:ok, _} =
        Versions.write(ctx.intake, ctx.admin, %{"address" => "GET /v2/stock"},
          why: "Moves",
          starts_on: day
        )

      put = &Alternera.TenantFeatures.put(ctx.tenant, :requests, &1, ctx.admin)
      {:ok, _} = put.(false)
      assert Versions.apply_due(day) == 0
      assert reload(ctx).version == 1

      {:ok, _} = put.(true)
      assert Versions.apply_due(day) == 1
      assert reload(ctx).version == 2
    end

    test "a coming change waits for its day, gives the builder a task ahead, then is a version",
         ctx do
      today = Date.utc_today()
      day = Date.add(today, 30)

      assert {:ok, %{coming: coming}} =
               Versions.write(ctx.intake, ctx.admin, %{"address" => "GET /v2/stock"},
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
               Versions.write(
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
        Versions.write(ctx.intake, ctx.admin, %{"often" => "Hourly"},
          why: "a",
          starts_on: Date.add(Date.utc_today(), 5)
        )

      {:ok, %{coming: other}} =
        Versions.write(ctx.intake, ctx.admin, %{"address" => "/v3"},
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

    test "with a day ahead it is a coming change", ctx do
      day = Date.add(Date.utc_today(), 40)

      {:ok, message} =
        Threads.suggest(ctx.message, ctx.admin, [
          %{answer: "address", value: "GET /v2/stock", starts_on: Date.to_iso8601(day)}
        ])

      [first] = message.suggestions
      assert first["starts_on"] == Date.to_iso8601(day)
      {:ok, _message} = Threads.apply_suggestion(message, ctx.admin, first["id"])
      assert {:ok, %{coming: [%{starts_on: ^day}]}} = Versions.list(reload(ctx), ctx.admin)
      assert reload(ctx).version == 1
    end

    test "made out of date by a later change of its answer, it is refused", ctx do
      {:ok, message} =
        Threads.suggest(ctx.message, ctx.admin, [
          %{answer: "address", value: "GET /v2/stock"},
          %{answer: "often", value: "Hourly"}
        ])

      [stale, fresh] = message.suggestions
      assert stale["version"] == 1

      # The address is changed after the suggestion: applying it would undo that.
      {:ok, _} = Versions.write(reload(ctx), ctx.admin, %{"address" => "GET /v3/stock"})
      intake = reload(ctx)
      {:ok, %{saved: saved}} = Versions.list(intake, ctx.admin)

      assert Threads.stale?(saved, intake, message, stale)
      refute Threads.stale?(saved, intake, message, fresh)

      assert {:error, reason} = Threads.apply_suggestion(message, ctx.admin, stale["id"])
      assert reason =~ "changed after this was suggested"
      assert reload(ctx).answers["address"] == "GET /v3/stock"

      # One from before suggestions kept their version counts from the
      # message's time.
      legacy = Map.delete(stale, "version")
      assert Threads.stale?(saved, intake, message, legacy)
    end
  end
end
