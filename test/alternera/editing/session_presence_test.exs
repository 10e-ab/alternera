defmodule Alternera.Editing.SessionPresenceTest do
  @moduledoc """
  Where everyone is in an editing session: the node and field each participant
  is in, who is typing in which field, and that nothing is locked.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers

  alias Alternera.Editing.Session

  setup do
    ctx = setup_session(typing_ms: 100)
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
    {_pid, b, _snap} = join_as(ctx.session, ctx.bob, :b)
    # The joins' own presence messages, before each test's.
    _snapshot = Session.snapshot(ctx.session)
    flush()
    Map.merge(ctx, %{a: a, b: b})
  end

  defp flush do
    receive do
      _message -> flush()
    after
      50 -> :ok
    end
  end

  defp participant(participants, id), do: Enum.find(participants, &(&1.id == id))

  test "a participant's node and field reach everyone", ctx do
    Session.focus(ctx.session, ctx.a, "tag", "description")

    assert_receive {:b, {:editing, _, {:presence, participants}}}
    assert %{focus: "tag", field: "description", typing: nil} = participant(participants, ctx.a)

    Session.focus(ctx.session, ctx.a, "tag")
    assert_receive {:b, {:editing, _, {:presence, participants}}}
    assert %{focus: "tag", field: nil} = participant(participants, ctx.a)

    Session.focus(ctx.session, ctx.a, nil)
    assert_receive {:b, {:editing, _, {:presence, participants}}}
    assert %{focus: nil, field: nil} = participant(participants, ctx.a)
  end

  test "the same focus twice is told once", ctx do
    Session.focus(ctx.session, ctx.a, "tag", "description")
    assert_receive {:b, {:editing, _, {:presence, _}}}
    Session.focus(ctx.session, ctx.a, "tag", "description")
    refute_receive {:b, {:editing, _, {:presence, _}}}, 100
  end

  test "a change to a field shows its participant typing there, for typing_ms", ctx do
    {:ok, _rev} = Session.apply(ctx.session, ctx.a, set_tag("description", "ada's"))

    assert_receive {:b, {:editing, _, {:presence, participants}}}
    assert %{typing: %{node: "tag", field: "description"}} = participant(participants, ctx.a)

    assert_receive {:b, {:editing, _, {:presence, participants}}}, 1_000
    assert %{typing: nil} = participant(participants, ctx.a)
  end

  test "a structural change shows no typing", ctx do
    {:ok, _rev} = Session.apply(ctx.session, ctx.a, %{"type" => "remove_node", "id" => "tag"})
    refute_receive {:b, {:editing, _, {:presence, _}}}, 200
  end

  test "nothing is locked: the later change to a field wins", ctx do
    Session.focus(ctx.session, ctx.a, "tag", "description")
    {:ok, _} = Session.apply(ctx.session, ctx.a, set_tag("description", "ada's"))
    {:ok, _} = Session.apply(ctx.session, ctx.b, set_tag("description", "bob's"))

    assert [%{"description" => "bob's"} | _] =
             Session.snapshot(ctx.session).document["before"]
  end

  test "a pointer or caret reaches the others, not its sender", ctx do
    pointer = %{"node" => "tag", "field" => nil, "rx" => 0.25, "ry" => 0.5}
    Session.cursor(ctx.session, ctx.a, :pointer, pointer)

    assert_receive {:b,
                    {:editing, _,
                     {:cursor,
                      %{participant_id: a, name: "Ada", kind: :pointer, position: ^pointer}}}}

    assert a == ctx.a
    refute_receive {:a, {:editing, _, {:cursor, _}}}, 100

    caret = %{"node" => "tag", "field" => "description", "offset" => 4}
    Session.cursor(ctx.session, ctx.b, :caret, caret)
    assert_receive {:a, {:editing, _, {:cursor, %{name: "Bob", kind: :caret, position: ^caret}}}}

    Session.cursor(ctx.session, ctx.b, :caret, nil)
    assert_receive {:a, {:editing, _, {:cursor, %{kind: :caret, position: nil}}}}
  end

  test "a cursor from a participant not in the session goes nowhere", ctx do
    Session.cursor(ctx.session, "lv:nobody", :pointer, %{"node" => "tag"})
    refute_receive {_tag, {:editing, _, {:cursor, _}}}, 100
  end

  # The flow hands its draft to the editor so (`FlowParallel.set_layout/3`):
  # the session is never without a participant in between, and the two are
  # never shown side by side.
  test "a join that replaces the joining process's own participant takes its place", ctx do
    ids = fn ->
      ctx.session |> Session.snapshot() |> Map.fetch!(:participants) |> Enum.map(& &1.id)
    end

    {:ok, flow, _snapshot} = Session.join(ctx.session, ctx.ada, quiet: true)
    {:ok, editor, snapshot} = Session.join(ctx.session, ctx.ada, replaces: flow)

    refute flow in Enum.map(snapshot.participants, & &1.id)
    assert editor in ids.()
    refute flow in ids.()

    # Another process's participant is not this join's to take.
    {:ok, _editor, _snapshot} = Session.join(ctx.session, ctx.ada, replaces: ctx.a)
    assert ctx.a in ids.()
  end
end
