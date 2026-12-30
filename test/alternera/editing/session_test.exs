defmodule Alternera.Editing.SessionTest do
  @moduledoc """
  The editing session of a pipeline: joining, operations reaching every
  participant in order, the draft row as the source of truth, the
  compare-and-set against another instance's session, saving through the
  pipeline's own action, and outside writes.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.LoopOrphans
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  defp rewrite(id, value \\ "1") do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => value}}]}
    }
  end

  setup do
    tenant = create_tenant(%{name: "Editing #{System.unique_integer([:positive])}"})
    admin = create_user(%{name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")
    viewer = create_user(%{name: "Vic"})
    create_membership(viewer, tenant, "log_viewer")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        before: [rewrite("tag")]
      })
      |> Ash.create!(actor: admin)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    %{
      tenant: tenant,
      admin: admin,
      viewer: viewer,
      pipeline: pipeline,
      key: key,
      session: session
    }
  end

  # The test environment logs nothing; the session's warnings are let
  # through for the refusal tests.
  defp warnings(fun) do
    Alternera.LogLevelHelpers.raise_module_level(Session, :warning)
    capture_log([level: :warning], fun)
  end

  defp draft(%{tenant: tenant, pipeline: pipeline}) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :pipeline, document_id: pipeline.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: tenant.id)
  end

  # A second participant: a process that forwards what it receives.
  defp join_from_other(session, actor, opts \\ []) do
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, id, snap} = Session.join(session, actor, opts)
        send(parent, {:joined, self(), id, snap})
        forward(parent)
      end)

    assert_receive {:joined, ^pid, id, snap}, 2_000
    {pid, id, snap}
  end

  defp forward(parent) do
    receive do
      :stop ->
        :ok

      message ->
        send(parent, {:other, message})
        forward(parent)
    end
  end

  test "join returns a snapshot of the stored pipeline and starts a draft at rev 0", ctx do
    {:ok, participant, snap} = Session.join(ctx.session, ctx.admin)

    assert is_binary(participant)
    assert snap.rev == 0
    assert snap.dirty == false
    assert [%{"id" => "tag"}] = snap.document["before"]
    assert [%{name: "Ada", mode: :edit}] = snap.participants
    assert %Draft{rev: 0, dirty: false} = draft(ctx)
  end

  test "opening the same key twice gives the same session", ctx do
    assert {:ok, pid} = Sessions.open(ctx.key)
    assert pid == ctx.session
  end

  test "a log viewer may watch but not edit", ctx do
    log =
      warnings(fn ->
        assert {:error, :denied} = Session.join(ctx.session, ctx.viewer, mode: :edit)
      end)

    assert log =~ "refused"
    assert {:ok, participant, _snap} = Session.join(ctx.session, ctx.viewer, mode: :watch)

    capture_log(fn ->
      assert {:error, :watching} =
               Session.apply(ctx.session, participant, %{
                 "type" => "set_meta",
                 "field" => "name",
                 "value" => "x"
               })
    end)
  end

  test "an operation is written to the draft and reaches every participant", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)
    {_other, _other_id, _} = join_from_other(ctx.session, ctx.admin)

    op = %{"type" => "insert_node", "list" => "before", "node" => rewrite("second")}
    assert {:ok, 1} = Session.apply(ctx.session, participant, op)

    key = ctx.key

    assert_receive {:editing, ^key,
                    {:ops, 1, [%{op: %{"type" => "insert_node"}, by: "Ada", rev: 1}]}}

    assert_receive {:other, {:editing, ^key, {:ops, 1, [_]}}}

    draft = draft(ctx)
    assert draft.rev == 1
    assert draft.dirty
    assert ["tag", "second"] == Enum.map(draft.document["before"], & &1["id"])
    assert [%{"type" => "insert_node", "by" => "Ada", "rev" => 1}] = draft.log
    refute inspect(draft.log) =~ "x-tag"
  end

  test "operations from two participants are applied in one order with no gap", ctx do
    {:ok, a, _} = Session.join(ctx.session, ctx.admin)
    {_pid, b, _} = join_from_other(ctx.session, ctx.admin)

    tasks =
      for {participant, n} <- Enum.flat_map(1..20, &[{a, "a#{&1}"}, {b, "b#{&1}"}]) do
        Task.async(fn ->
          Session.apply(ctx.session, participant, %{
            "type" => "set_label",
            "key" => n,
            "value" => n
          })
        end)
      end

    revs = tasks |> Task.await_many(10_000) |> Enum.map(fn {:ok, rev} -> rev end)
    assert Enum.sort(revs) == Enum.to_list(1..40)
    assert draft(ctx).rev == 40
  end

  test "an observer is told the draft changed, without being a participant", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)
    parent = self()
    observer = spawn(fn -> forward(parent) end)
    :ok = Session.observe(ctx.session, observer)

    assert Enum.map(Session.snapshot(ctx.session).participants, & &1.id) == [participant]

    Session.apply(ctx.session, participant, %{
      "type" => "set_node",
      "id" => "tag",
      "field" => "enabled",
      "value" => false
    })

    key = ctx.key
    assert_receive {:other, {:editing_observed, ^key}}

    :ok = Session.unobserve(ctx.session, observer)
    flush_forwarded()

    Session.apply(ctx.session, participant, %{
      "type" => "set_node",
      "id" => "tag",
      "field" => "enabled",
      "value" => true
    })

    refute_receive {:other, {:editing_observed, _}}, 100
    send(observer, :stop)
  end

  # The flow view draws the draft its user has open: who joins or leaves
  # changes that; where someone's cursor is does not, and a typist's
  # every focus must not make it run the draft again.
  test "an observer is told of a join and a leave, not of a focus", ctx do
    parent = self()
    observer = spawn(fn -> forward(parent) end)
    :ok = Session.observe(ctx.session, observer)
    key = ctx.key

    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)
    assert_receive {:other, {:editing_observed, ^key}}
    flush_forwarded()

    Session.focus(ctx.session, participant, "tag")
    _ = Session.snapshot(ctx.session)
    refute_receive {:other, {:editing_observed, _}}, 100

    :ok = Session.leave(ctx.session, participant)
    assert_receive {:other, {:editing_observed, ^key}}
    send(observer, :stop)
  end

  test "an observer that goes down is dropped, and observing twice watches once", ctx do
    observer = spawn(fn -> receive(do: (:stop -> :ok)) end)
    :ok = Session.observe(ctx.session, observer)
    :ok = Session.observe(ctx.session, observer)
    assert ctx.session |> :sys.get_state() |> Map.fetch!(:observers) |> Map.values() == [observer]

    ref = Process.monitor(observer)
    send(observer, :stop)
    assert_receive {:DOWN, ^ref, :process, ^observer, _reason}

    # The session takes its own :DOWN, which may come after ours.
    assert observers_drained?(ctx.session, 50)
  end

  defp observers_drained?(_session, 0), do: false

  defp observers_drained?(session, tries) do
    if session |> :sys.get_state() |> Map.fetch!(:observers) == %{} do
      true
    else
      Process.sleep(10)
      observers_drained?(session, tries - 1)
    end
  end

  # `observed?/1` is an allow-list: a broadcast it does not name never
  # reaches the observers. Every broadcast the session makes is classified
  # here, so a new one fails this test until it is decided whether it
  # changes what an observer (the flow view) draws, and `observed?/1` and
  # this list are updated together.
  test "every broadcast is classified for the observers" do
    # A divergence leaves the draft as it was, but the flow asks about it,
    # and a Workbench tab hears of no save on the tenant's topic.
    told = ~w(ops resync committed discarded diverged)

    not_told = %{
      # A join and a leave tell the observers themselves (`notify_observers/1`);
      # a focus, typing and another instance's participants change nothing drawn.
      "presence" => :joins_and_leaves_only,
      # Each follows an operation, which is told.
      "changes" => :follows_ops,
      "errors" => :follows_ops,
      "activity" => :follows_ops
    }

    tags =
      ~r/broadcast\(\s*state,\s*\{?:([a-z_]+)/
      |> Regex.scan(File.read!("lib/alternera/editing/session.ex"), capture: :all_but_first)
      |> List.flatten()
      |> MapSet.new()

    assert tags == MapSet.new(told ++ Map.keys(not_told))
  end

  # The flow view observes from its mount and a Workbench tab's draw: a
  # session busy with something else must not hold either up.
  test "observing and unobserving never wait on the session", ctx do
    :ok = :sys.suspend(ctx.session)

    try do
      task =
        Task.async(fn ->
          {Session.observe(ctx.session, self()), Session.unobserve(ctx.session, self())}
        end)

      assert Task.yield(task, 200) == {:ok, {:ok, :ok}}
    after
      :ok = :sys.resume(ctx.session)
    end
  end

  defp flush_forwarded do
    receive do
      {:other, _} -> flush_forwarded()
    after
      50 -> :ok
    end
  end

  test "a refused operation changes nothing and is logged", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    log =
      warnings(fn ->
        assert {:error, :gone} =
                 Session.apply(ctx.session, participant, %{
                   "type" => "remove_node",
                   "id" => "nobody"
                 })
      end)

    assert log =~ "refused"
    assert draft(ctx).rev == 0
  end

  test "the save check's errors reach the participants after an operation", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_settings",
      "id" => "tag",
      "settings" => %{"rewrites" => "not a list"}
    })

    key = ctx.key
    assert_receive {:editing, ^key, {:errors, errors}}
    assert Map.has_key?(errors, "tag")

    Session.apply(ctx.session, participant, %{
      "type" => "set_settings",
      "id" => "tag",
      "settings" => rewrite("tag")["settings"]
    })

    assert_receive {:editing, ^key, {:errors, errors}}
    assert errors == %{}
  end

  test "a role revoked mid-session refuses the next operation", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Alternera.Accounts.UserTenantMembership
    |> Ash.Query.filter(user_id == ^ctx.admin.id)
    |> Ash.read_one!(authorize?: false, tenant: ctx.tenant.id)
    |> Ash.Changeset.for_update(:update, %{role: :log_viewer})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    capture_log(fn ->
      assert {:error, :denied} =
               Session.apply(ctx.session, participant, %{
                 "type" => "set_meta",
                 "field" => "name",
                 "value" => "x"
               })
    end)
  end

  test "a draft another instance moved is reloaded, the operation re-applied, the participants resynced",
       ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    # Another instance's session writes rev 1 behind this one's back.
    row = draft(ctx)
    moved = Map.put(row.document, "labels", %{"from" => "elsewhere"})

    row
    |> Ash.Changeset.for_update(:apply_op, %{
      base_rev: 0,
      document: moved,
      entry: %{"type" => "set_label"},
      last_editor: "other"
    })
    |> Ash.update!(actor: SystemActor.new(), tenant: ctx.tenant.id)

    assert {:ok, 2} =
             Session.apply(ctx.session, participant, %{
               "type" => "set_label",
               "key" => "here",
               "value" => "1"
             })

    key = ctx.key
    assert_receive {:editing, ^key, {:resync, snap}}
    assert snap.rev == 2
    assert snap.document["labels"] == %{"from" => "elsewhere", "here" => "1"}
    assert draft(ctx).document["labels"] == %{"from" => "elsewhere", "here" => "1"}
  end

  test "save runs the pipeline's update as the saver and leaves a clean draft", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_meta",
      "field" => "description",
      "value" => "Saved together"
    })

    assert {:ok, %{created: false, version_id: version_id, by: "Ada"}} =
             Session.commit(ctx.session, participant)

    assert is_binary(version_id)

    key = ctx.key
    assert_receive {:editing, ^key, {:committed, %{version_id: ^version_id}}}
    assert_receive {:editing, ^key, {:resync, %{dirty: false}}}

    stored = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    assert stored.description == "Saved together"

    [version] =
      Pipeline.Version
      |> Ash.Query.filter(id == ^version_id)
      |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)

    assert version.user_id == ctx.admin.id

    draft = draft(ctx)
    refute draft.dirty
    assert draft.rev == 2
    assert DateTime.compare(draft.base_updated_at, stored.updated_at) == :eq
  end

  # The editor shows them: `ValidateDeclarations` puts a save's warnings
  # on the record's metadata, which the session hands back.
  test "a save returns its warnings", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_parameters",
      "parameters" => [%{"name" => "region", "type" => "text", "required" => false}]
    })

    assert {:ok, %{warnings: warnings}} = Session.commit(ctx.session, participant)
    assert "parameter region is declared and no step reads it" in warnings

    Session.apply(ctx.session, participant, %{"type" => "set_parameters", "parameters" => []})
    assert {:ok, %{warnings: []}} = Session.commit(ctx.session, participant)
  end

  # Spec 061: the list page under the editor skips its own save's mark.
  test "a save carries the saving participant's process as the change origin", ctx do
    Phoenix.PubSub.subscribe(Alternera.PubSub, "pipelines:#{ctx.tenant.id}")
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_meta",
      "field" => "description",
      "value" => "From the page"
    })

    assert {:ok, _} = Session.commit(ctx.session, participant)

    me = self()
    id = ctx.pipeline.id
    assert_receive {:pipeline_changed, _, ^id, %{origin: ^me, actor_name: "Ada"}}
  end

  test "an outside write with an API key names the key, not its user", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_meta",
      "field" => "description",
      "value" => "mine"
    })

    agent = Ash.Resource.put_metadata(ctx.admin, :api_key, %{name: "deploy-agent"})

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "theirs"})
    |> Ash.update!(actor: agent)

    key = ctx.key
    assert_receive {:editing, ^key, {:diverged, %{by: "deploy-agent"}}}, 2_000
    assert draft(ctx).diverged_by == "deploy-agent"
  end

  test "an outside write marks the session diverged; save is refused; take theirs reloads", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_meta",
      "field" => "description",
      "value" => "mine"
    })

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "theirs"})
    |> Ash.update!(actor: ctx.admin)

    key = ctx.key
    assert_receive {:editing, ^key, {:diverged, %{by: "Ada"}}}, 2_000

    capture_log(fn ->
      assert {:error, {:base_moved, %{by: "Ada"}}} = Session.commit(ctx.session, participant)
    end)

    assert draft(ctx).diverged_at

    assert {:ok, snap} = Session.resolve_divergence(ctx.session, participant, :take_theirs)
    assert snap.document["description"] == "theirs"
    assert snap.diverged == nil
    refute snap.dirty
  end

  test "overwrite saves over an outside write", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_meta",
      "field" => "description",
      "value" => "mine"
    })

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "theirs"})
    |> Ash.update!(actor: ctx.admin)

    key = ctx.key
    assert_receive {:editing, ^key, {:diverged, _}}, 2_000

    assert {:ok, %{created: false}} =
             Session.resolve_divergence(ctx.session, participant, :overwrite)

    assert Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).description ==
             "mine"
  end

  test "an outside write on a draft without edits is followed quietly", ctx do
    {:ok, _participant, _} = Session.join(ctx.session, ctx.admin)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "theirs"})
    |> Ash.update!(actor: ctx.admin)

    key = ctx.key

    assert_receive {:editing, ^key,
                    {:resync, %{document: %{"description" => "theirs"}, diverged: nil}}},
                   2_000

    refute_received {:editing, ^key, {:diverged, _}}
  end

  # `dirty` stays set once anyone wrote; what the draft changes says
  # whether a save elsewhere would lose anything. The editors call such a
  # draft one with no unsaved changes.
  test "an outside write on a draft whose edits were undone is followed quietly", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)
    original = ctx.pipeline.description

    for value <- ["mine", original] do
      Session.apply(ctx.session, participant, %{
        "type" => "set_meta",
        "field" => "description",
        "value" => value
      })
    end

    assert %{dirty: true, changes: []} = Session.snapshot(ctx.session)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "theirs"})
    |> Ash.update!(actor: ctx.admin)

    key = ctx.key

    assert_receive {:editing, ^key,
                    {:resync, %{document: %{"description" => "theirs"}, diverged: nil}}},
                   2_000

    refute_received {:editing, ^key, {:diverged, _}}
    assert %{dirty: false, diverged: nil} = Session.snapshot(ctx.session)
  end

  test "a save the action refuses returns its error and keeps the draft", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "set_settings",
      "id" => "tag",
      "settings" => %{"rewrites" => "bad"}
    })

    capture_log(fn ->
      assert {:error, %Ash.Error.Invalid{}} = Session.commit(ctx.session, participant)
    end)

    assert draft(ctx).dirty
  end

  test "discard returns the copy to the stored pipeline", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)
    Session.apply(ctx.session, participant, %{"type" => "remove_node", "id" => "tag"})
    assert :ok = Session.discard(ctx.session, participant)
    assert [%{"id" => "tag"}] = Session.snapshot(ctx.session).document["before"]
    refute draft(ctx).dirty
  end

  test "discard deletes the pipeline Make it a pipeline made for the draft", ctx do
    made =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "Orders loop #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        private: true,
        labels: LoopOrphans.label(),
        implementation: [%{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "x"}}]
      })
      |> Ash.create!(actor: ctx.admin)

    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)

    Session.apply(ctx.session, participant, %{
      "type" => "insert_node",
      "list" => "before",
      "node" => %{
        "id" => "loop",
        "type" => "for_each",
        "settings" => %{
          "pipeline_id" => made.id,
          "each" => %{"in" => "vars", "name" => "list"},
          "targets" => []
        }
      }
    })

    assert :ok = Session.discard(ctx.session, participant)

    assert [] =
             Pipeline
             |> Ash.Query.filter(id == ^made.id)
             |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp made_pipeline(ctx) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      name: "Orders loop #{System.unique_integer([:positive])}",
      host_pattern: "api.example.com",
      private: true,
      labels: LoopOrphans.label(),
      implementation: [%{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "x"}}]
    })
    |> Ash.create!(actor: ctx.admin)
  end

  defp point_loop_at(ctx, participant, made) do
    Session.apply(ctx.session, participant, %{
      "type" => "insert_node",
      "list" => "before",
      "node" => %{
        "id" => "loop",
        "type" => "for_each",
        "settings" => %{
          "pipeline_id" => made.id,
          "each" => %{"in" => "vars", "name" => "list"},
          "targets" => []
        }
      }
    })
  end

  defp exists?(ctx, made),
    do:
      Pipeline
      |> Ash.Query.filter(id == ^made.id)
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false) != []

  # The draft row outlives a discard: what an earlier round made is not
  # this round's to delete, though a step of this round points at it.
  test "discard keeps what Make it a pipeline made in an earlier round", ctx do
    made = made_pipeline(ctx)
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)
    Session.apply(ctx.session, participant, %{"type" => "remove_node", "id" => "tag"})
    assert :ok = Session.discard(ctx.session, participant)

    point_loop_at(ctx, participant, made)
    assert :ok = Session.discard(ctx.session, participant)

    assert exists?(ctx, made)
  end

  test "take theirs deletes what Make it a pipeline made for the draft", ctx do
    {:ok, participant, _} = Session.join(ctx.session, ctx.admin)
    made = made_pipeline(ctx)
    point_loop_at(ctx, participant, made)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "theirs"})
    |> Ash.update!(actor: ctx.admin)

    key = ctx.key
    assert_receive {:editing, ^key, {:diverged, _}}, 2_000

    assert {:ok, _snap} = Session.resolve_divergence(ctx.session, participant, :take_theirs)
    refute exists?(ctx, made)
  end

  test "a new pipeline: edits, then save creates it and stops the session", ctx do
    key = Sessions.new_key(ctx.tenant.id, :pipeline)
    {:ok, session} = Sessions.open(key)
    ref = Process.monitor(session)
    {:ok, participant, snap} = Session.join(session, ctx.admin)
    assert snap.document["before"] == []

    Session.apply(session, participant, %{
      "type" => "set_meta",
      "field" => "name",
      "value" => "Brand new #{System.unique_integer([:positive])}"
    })

    Session.apply(session, participant, %{
      "type" => "set_meta",
      "field" => "host_pattern",
      "value" => "new.example.com"
    })

    # An enabled pipeline is created with a response source (`Kinds.Pipeline`).
    Session.apply(session, participant, %{
      "type" => "insert_node",
      "list" => "implementation",
      "index" => 0,
      "node" => %{"type" => "upstream", "id" => "upstream"}
    })

    assert {:ok, %{created: true, pipeline_id: id}} = Session.commit(session, participant)
    assert_receive {:DOWN, ^ref, :process, _, :normal}

    assert %Pipeline{host_pattern: "new.example.com"} =
             Ash.get!(Pipeline, id, authorize?: false, tenant: ctx.tenant.id)
  end

  test "a process that holds it keeps an idle session, until it exits", ctx do
    key = Sessions.new_key(ctx.tenant.id, :pipeline)
    {:ok, session} = Sessions.open(key, idle_ms: 100)
    ref = Process.monitor(session)

    {:ok, holder} = Agent.start(fn -> nil end)
    :ok = Agent.get(holder, fn _ -> Session.hold(session) end)
    :ok = Agent.get(holder, fn _ -> Session.hold(session) end)
    {:ok, participant, %{participants: [_only_one]}} = Session.join(session, ctx.admin)
    :ok = Session.leave(session, participant)

    refute_receive {:DOWN, ^ref, :process, _, _}, 300

    Agent.stop(holder)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1_000
  end

  test "a session let go idles out, unless another process holds it too", ctx do
    {:ok, session} = Sessions.open(Sessions.new_key(ctx.tenant.id, :pipeline), idle_ms: 100)
    ref = Process.monitor(session)
    {:ok, other} = Agent.start(fn -> :ok = Session.hold(session) end)
    :ok = Session.hold(session)

    :ok = Session.release(session)
    refute_receive {:DOWN, ^ref, :process, _, _}, 300

    Agent.cast(other, fn _ -> Session.release(session) end)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1_000
    Agent.stop(other)
  end

  test "leaving, and a participant going down, remove it; the idle session stops and the draft stays",
       ctx do
    key = Sessions.key(ctx.tenant.id, :pipeline, ctx.pipeline.id)
    DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, ctx.session)
    {:ok, session} = Sessions.open(key, idle_ms: 300)
    ref = Process.monitor(session)

    {pid, _other, _} = join_from_other(session, ctx.admin)
    {:ok, participant, _} = Session.join(session, ctx.admin)
    send(pid, :stop)
    assert_receive {:editing, ^key, {:presence, [%{name: "Ada"}]}}, 1_000

    :ok = Session.leave(session, participant)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1_000
    assert %Draft{} = draft(ctx)
  end

  test "deleting the pipeline tells the participants and stops the session", ctx do
    {:ok, _participant, _} = Session.join(ctx.session, ctx.admin)
    ref = Process.monitor(ctx.session)

    Ash.destroy!(ctx.pipeline, actor: ctx.admin)

    key = ctx.key
    assert_receive {:editing, ^key, :discarded}, 2_000
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 2_000
  end
end
