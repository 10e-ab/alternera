defmodule Alternera.Editing.SessionCrashTest do
  @moduledoc """
  A session that crashes ends alone (`Editing.SessionSupervisor`): it is
  not restarted, its draft row is what the next open resumes, and no
  number of crashes reaches the other sessions under the supervisor. A
  key that keeps crashing is not started again for a while
  (`Editing.SessionCrashes`).
  """

  # async: false — sessions are registered in the application-wide
  # registries and started under its one `Editing.SessionSupervisor`,
  # whose pid the test asserts does not change.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.Editing.Session
  alias Alternera.Editing.SessionCrashes
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.SessionSupervisor
  alias Alternera.Editing.SessionWatch
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Review.Sessions, as: ReviewSessions

  setup do
    tenant = create_tenant(%{name: "Crash #{System.unique_integer([:positive])}"})
    admin = create_user(%{name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")

    [one, two] =
      for name <- ["One", "Two"] do
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{String.downcase(name)}.example.com"
        })
        |> Ash.create!(actor: admin)
      end

    keys = [
      Sessions.key(tenant.id, :pipeline, one.id),
      Sessions.key(tenant.id, :pipeline, two.id)
    ]

    on_exit(fn ->
      pids = Enum.map(keys, &Sessions.lookup/1) ++ [ReviewSessions.lookup(tenant.id)]

      for pid <- pids, pid != nil, do: DynamicSupervisor.terminate_child(SessionSupervisor, pid)
    end)

    %{tenant: tenant, admin: admin, crashing: hd(keys), other: List.last(keys)}
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  test "a crashed session is not restarted; the next open resumes its draft", ctx do
    {:ok, session} = Sessions.open(ctx.crashing, idle_ms: 60_000)
    {:ok, participant, _snapshot} = Session.join(session, ctx.admin)
    :ok = SessionWatch.watch(session, {:editing, ctx.crashing})
    me = self()

    # Registered means monitoring (`SessionWatch`): the kill is then told.
    assert_eventually(fn ->
      assert [_watcher] =
               Registry.lookup(Alternera.Editing.SessionWatchRegistry, {me, session, :editing})
    end)

    assert {:ok, 1} =
             Session.apply(session, participant, %{
               "type" => "set_meta",
               "field" => "name",
               "value" => "Kept in the draft"
             })

    kill(session)

    # Its participant hears it, in the envelope it routes the session's messages by.
    assert_receive {:editing, key, {:session_down, ^session, :killed}}
    assert key == ctx.crashing

    # Nothing started in its place.
    assert_eventually(fn -> assert Sessions.lookup(ctx.crashing) == nil end)

    {:ok, fresh} = Sessions.open(ctx.crashing, idle_ms: 60_000)
    assert fresh != session
    snapshot = Session.snapshot(fresh)
    assert snapshot.document["name"] == "Kept in the draft"
    assert snapshot.rev == 1
    assert snapshot.participants == []
  end

  test "a session crashing over and over never takes the other sessions down", ctx do
    # `Editing.SessionCrashes` would refuse the key after three crashes;
    # here the supervisor itself is what is tested.
    Application.put_env(:alternera, :editing_session_crash_limit, {100, 60_000})
    on_exit(fn -> Application.delete_env(:alternera, :editing_session_crash_limit) end)

    supervisor = Process.whereis(SessionSupervisor)
    {:ok, other} = Sessions.open(ctx.other, idle_ms: 60_000)
    {:ok, review} = ReviewSessions.open(ctx.tenant.id, idle_ms: 60_000)

    # The default restart intensity is 3 in 5 s: ten crashes within it took
    # the supervisor, and every session under it, down while sessions were
    # restarted.
    for _crash <- 1..10 do
      {:ok, session} = Sessions.open(ctx.crashing, idle_ms: 60_000)
      kill(session)
    end

    assert Process.whereis(SessionSupervisor) == supervisor
    assert Process.alive?(other)
    assert Process.alive?(review)
    assert Sessions.lookup(ctx.other) == other
    assert ReviewSessions.lookup(ctx.tenant.id) == review
  end

  test "a key whose session crashed three times in a minute is not started again", ctx do
    for _crash <- 1..3 do
      {:ok, session} = Sessions.open(ctx.crashing, idle_ms: 60_000)
      kill(session)
    end

    # The crashes reach `Editing.SessionCrashes` as its monitors fire. The
    # test environment logs nothing; its error is let through here.
    Logger.put_module_level(SessionCrashes, :error)
    on_exit(fn -> Logger.delete_module_level(SessionCrashes) end)

    log =
      capture_log(fn ->
        assert_eventually(fn -> assert SessionCrashes.crash_loop?(ctx.crashing) end)
        assert {:error, :crash_loop} = Sessions.open(ctx.crashing, idle_ms: 60_000)
      end)

    assert log =~ "crashed 3 times"
    assert {:error, :crash_loop} = Sessions.open_and_join(ctx.crashing, ctx.admin)

    # Another document's session is not held back.
    assert {:ok, _pid} = Sessions.open(ctx.other, idle_ms: 60_000)
  end

  test "an idle stop or a shutdown is not counted as a crash", ctx do
    for _stop <- 1..3 do
      {:ok, session} = Sessions.open(ctx.crashing, idle_ms: 60_000)
      ref = Process.monitor(session)
      :ok = DynamicSupervisor.terminate_child(SessionSupervisor, session)
      assert_receive {:DOWN, ^ref, :process, ^session, :shutdown}
    end

    assert {:ok, _pid} = Sessions.open(ctx.crashing, idle_ms: 60_000)
  end

  test "a review session that keeps crashing is not started again either", ctx do
    for _crash <- 1..3 do
      {:ok, session} = ReviewSessions.open(ctx.tenant.id, idle_ms: 60_000)
      kill(session)
    end

    capture_log(fn ->
      assert_eventually(fn -> assert SessionCrashes.crash_loop?({:review, ctx.tenant.id}) end)
      assert {:error, :crash_loop} = ReviewSessions.open(ctx.tenant.id, idle_ms: 60_000)
    end)
  end
end
