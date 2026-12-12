defmodule Alternera.Editing.SessionActivityTest do
  @moduledoc """
  The activity of an editing session: the draft log, as the snapshot and
  `{:activity, _}` messages carry it.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  setup do
    ctx = setup_session()
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
    Map.put(ctx, :a, a)
  end

  test "each operation is told as activity after its ops", ctx do
    {:ok, _rev} = Session.apply(ctx.session, ctx.a, set_tag("description", "x"))

    assert_receive {:a, {:editing, _, {:ops, _, _}}}

    assert_receive {:a,
                    {:editing, _,
                     {:activity,
                      [%{"type" => "set_node", "by" => "Ada", "field" => "description"}]}}}
  end

  test "the snapshot holds the last 50 entries, oldest first", ctx do
    for n <- 1..55, do: {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("timeout_ms", n))

    activity = Session.snapshot(ctx.session).activity
    assert length(activity) == 50
    assert List.last(activity)["rev"] == 55
  end

  test "a save, take theirs and discard are logged by who did them", ctx do
    {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("description", "x"))
    {:ok, _info} = Session.commit(ctx.session, ctx.a)
    assert %{"type" => "save", "by" => "Ada"} = List.last(Session.snapshot(ctx.session).activity)

    {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("description", "y"))
    :ok = Session.discard(ctx.session, ctx.a)

    assert %{"type" => "discard", "by" => "Ada"} =
             List.last(Session.snapshot(ctx.session).activity)
  end

  test "an outside change is told as activity", ctx do
    {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("description", "x"))

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{description: "outside"})
    |> Ash.update!(actor: ctx.bob)

    assert_receive {:a, {:editing, _, {:diverged, _}}}, 2_000
    assert_receive {:a, {:editing, _, {:activity, [%{"type" => "diverged", "by" => "Bob"}]}}}
  end

  test "the activity survives the session", ctx do
    {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("description", "x"))
    :ok = Session.leave(ctx.session, ctx.a)
    :ok = DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, ctx.session)

    {:ok, session} = Sessions.open(ctx.key, idle_ms: 60_000)
    assert %{"type" => "set_node"} = List.last(Session.snapshot(session).activity)
    assert %Pipeline{} = ctx.pipeline
  end

  describe "the draft's changes" do
    test "each change reaches every participant, with who made it", ctx do
      {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("description", "x"))

      assert_receive {:a,
                      {:editing, _,
                       {:changes, [%{node: "tag", field: "description", to: "x", by: ["Ada"]}]}}}

      assert [%{field: "description"}] = Session.snapshot(ctx.session).changes
    end

    test "an added step is named, and a save empties the list", ctx do
      {:ok, _} =
        Session.apply(ctx.session, ctx.a, %{
          "type" => "insert_node",
          "list" => "before",
          "index" => 1,
          "node" => rewrite("added")
        })

      assert [%{kind: :added, node: "added", by: ["Ada"]}] = Session.snapshot(ctx.session).changes
      assert %{"type" => "insert_node", "node" => "added"} = List.last(draft(ctx).log)

      {:ok, _info} = Session.commit(ctx.session, ctx.a)
      assert Session.snapshot(ctx.session).changes == []
    end

    test "a rename keeps the step one item and logs its new id", ctx do
      {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("step_id", "tagger"))

      assert [%{kind: :renamed, from: "tag", to: "tagger", by: ["Ada"]}] =
               Session.snapshot(ctx.session).changes

      assert %{"field" => "step_id", "to" => "tagger"} = List.last(draft(ctx).log)
    end
  end
end
