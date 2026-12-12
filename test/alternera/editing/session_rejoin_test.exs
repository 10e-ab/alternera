defmodule Alternera.Editing.SessionRejoinTest do
  @moduledoc """
  A session that stops on its idle timer between its open and a join
  (`Editing.Rejoin`): the join is tried again on a session opened again,
  for editing sessions (`Editing.Sessions`) and the review session
  (`Review.Sessions`).
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Editing.Rejoin
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Review.Session, as: ReviewSession
  alias Alternera.Review.Sessions, as: ReviewSessions

  @idle_ms 20

  setup do
    tenant = create_tenant(%{name: "Rejoin #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")
    {:ok, tenant: tenant, ada: ada, key: Sessions.new_key(tenant.id, :pipeline)}
  end

  # The pause between open and join: until the session has stopped on its
  # idle timer (`:noproc` when it stopped before the monitor was set).
  defp idled_out(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 2_000
    assert reason in [:normal, :noproc]
  end

  # A join that, on its first `n` runs, waits for the session to idle out
  # first.
  defp join_after_idle(n, join) do
    runs = :counters.new(1, [])

    fn pid ->
      :counters.add(runs, 1, 1)
      if :counters.get(runs, 1) <= n, do: idled_out(pid)
      join.(pid)
    end
  end

  test "a session that idles out before the join is opened and joined again", ctx do
    test_pid = self()

    join =
      join_after_idle(1, fn pid ->
        send(test_pid, {:joining, pid})

        with {:ok, participant, snapshot} <- Session.join(pid, ctx.ada),
             do: {:ok, pid, participant, snapshot}
      end)

    assert {:ok, pid, participant, _snapshot} =
             Sessions.with_session(ctx.key, [idle_ms: @idle_ms], join)

    assert_received {:joining, first}
    assert_received {:joining, ^pid}
    refute first == pid
    refute Process.alive?(first)
    assert Process.alive?(pid)
    assert Sessions.lookup(ctx.key) == pid
    assert Session.held_by?(pid, participant, ctx.ada)
  end

  test "a session that keeps idling out gives :stopped", ctx do
    join = join_after_idle(1_000, &Session.join(&1, ctx.ada))

    assert Sessions.with_session(ctx.key, [idle_ms: @idle_ms], join) == {:error, :stopped}
  end

  test "open_and_join joins a running session", ctx do
    assert {:ok, pid, participant, %{document: _}} =
             Sessions.open_and_join(ctx.key, ctx.ada, [mode: :edit], idle_ms: 60_000)

    assert Sessions.lookup(ctx.key) == pid
    assert Session.held_by?(pid, participant, ctx.ada)
  end

  test "open_and_join returns the join's refusal as it is", ctx do
    stranger = create_user(%{name: "Stranger"})
    assert {:error, :denied} = Sessions.open_and_join(ctx.key, stranger, [], idle_ms: 60_000)
  end

  test "a review session that idles out before the join is opened and joined again", ctx do
    tenant_id = ctx.tenant.id

    join =
      join_after_idle(1, fn pid ->
        with {:ok, participant, _snapshot} <- ReviewSession.join(pid, ctx.ada, pid: self()),
             do: {:ok, pid, participant}
      end)

    open = fn -> ReviewSessions.open(tenant_id, idle_ms: @idle_ms) end

    assert {:ok, pid, participant} =
             Rejoin.run(open, join, "Review session of tenant #{tenant_id}")

    assert ReviewSessions.lookup(tenant_id) == pid
    :ok = ReviewSession.leave(pid, participant)
  end

  test "open_and_join joins the review session", ctx do
    assert {:ok, pid, participant, %{participants: [_ada]}} =
             ReviewSessions.open_and_join(ctx.tenant.id, ctx.ada, [pid: self()], idle_ms: 60_000)

    :ok = ReviewSession.leave(pid, participant)
  end

  test "a join that exits for another reason is not retried" do
    silent = spawn(fn -> receive do: (:stop -> :ok) end)
    opens = :counters.new(1, [])

    open = fn ->
      :counters.add(opens, 1, 1)
      {:ok, silent}
    end

    assert {:timeout, _call} =
             catch_exit(Rejoin.run(open, &GenServer.call(&1, :hello, 20), "Silent"))

    assert :counters.get(opens, 1) == 1
    send(silent, :stop)
  end
end
