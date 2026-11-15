defmodule AlterneraProxy.PluginHosts.PoolTest do
  # async: false — starts real JVMs (plugin_host, built with
  # `mvn package`); skipped when the host is not built.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.PluginHosts.{Host, Pool}
  alias AlterneraProxy.PluginHosts.Pool.Manager
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"
  @registry __MODULE__.Registry

  # PLUGIN_HOST_NATIVE=1 runs the same tests against the GraalVM native
  # image (target/plugin-host) instead of a JVM.
  @native System.get_env("PLUGIN_HOST_NATIVE") == "1"

  if not HostSpec.built?(@root) do
    @moduletag skip: "plugin_host is not built (mvn package)"
  end

  @moduletag :tmp_dir

  @fast [
    boot_timeout_ms: 30_000,
    ping_interval_ms: 200,
    ping_timeout_ms: 500,
    backoff_min_ms: 100,
    backoff_max_ms: 400,
    max_failures: 3,
    stable_after_ms: 60_000,
    stop_grace_ms: 2_000
  ]

  setup do
    start_supervised!({Registry, keys: :duplicate, name: @registry})
    :ok
  end

  defp start_pool(tmp_dir, opts) do
    spec =
      Keyword.get_lazy(opts, :spec, fn ->
        HostSpec.spec(
          native: @native,
          root: @root,
          routes: [@routes],
          debug_ops: true,
          log_path: Path.join(tmp_dir, "host.log")
        )
      end)

    pool =
      start_supervised!(
        {Pool,
         [name: "p", spec: spec, registry: @registry] ++
           Keyword.merge(@fast, Keyword.delete(opts, :spec))}
      )

    pool
  end

  defp call(op, input, opts \\ []), do: Pool.call("p", op, input, [registry: @registry] ++ opts)

  defp all_ready(pool, size) do
    assert wait_until(fn -> length(Registry.lookup(@registry, {:pool, "p"})) == size end),
           "the pool never had #{size} ready members"

    Pool.status(pool)
  end

  defp wait_until(fun, timeout \\ 30_000), do: wait_until(fun, now() + timeout, :deadline)

  defp wait_until(fun, deadline, :deadline) do
    cond do
      fun.() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline, :deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # `workers` processes calling `op` in a loop until told to stop; each
  # returns its results.
  defp load(workers, op, input) do
    for _ <- 1..workers do
      Task.async(fn ->
        Stream.repeatedly(fn ->
          receive do
            :stop -> :stop
          after
            0 -> call(op, input, deadline_ms: 5_000)
          end
        end)
        |> Enum.take_while(&(&1 != :stop))
      end)
    end
  end

  defp stop_load(tasks) do
    Enum.each(tasks, &send(&1.pid, :stop))
    tasks |> Task.await_many(30_000) |> List.flatten()
  end

  test "calls spread over the members", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 3, max: 3)
    pids = pool |> all_ready(3) |> Enum.map(& &1.os_pid)

    served =
      1..300
      |> Task.async_stream(fn _ -> call("debug.pid", %{}) end, max_concurrency: 30)
      |> Enum.map(fn {:ok, {:ok, %{"body" => pid}}} -> pid end)
      |> Enum.frequencies()

    assert Enum.sort(Map.keys(served)) == Enum.sort(pids)
    # Spread, not perfectly even: no member served fewer than a sixth.
    assert Enum.all?(Map.values(served), &(&1 >= 50))
  end

  test "a member that crashes fails only its own calls in flight", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 3, max: 3)
    [%{os_pid: victim} | _] = all_ready(pool, 3)

    tasks = load(6, "debug.sleep", %{"ms" => 20})
    Process.sleep(500)
    {_, 0} = System.cmd("kill", ["-KILL", "#{victim}"])
    Process.sleep(1_000)
    results = stop_load(tasks)

    {ok, failed} = Enum.split_with(results, &match?({:ok, _}, &1))
    # At most one call per worker can have been on the victim when it died.
    assert length(failed) <= 6
    assert Enum.all?(failed, &(&1 == {:error, :host_down}))
    assert length(ok) > 100

    statuses = all_ready(pool, 3)
    refute victim in Enum.map(statuses, & &1.os_pid)
  end

  test "a member that crashes is replaced in its own slot, after a backoff",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 2, max: 2)
    all_ready(pool, 2)
    [first, second] = Pool.members(pool)
    log = Path.join(tmp_dir, "host-1.log")
    logged = File.stat!(log).size

    killed_at = now()
    Process.exit(first, :kill)

    assert wait_until(fn ->
             match?([new, ^second] when new != first, Pool.members(pool))
           end)

    # The first crash of the minute waits 1 s before the next start.
    assert now() - killed_at >= 900
    assert pool |> all_ready(2) |> Enum.map(& &1.name) == ["p/1", "p/2"]
    # The replacement's OS process wrote to slot 1's log.
    assert wait_until(fn -> File.stat!(log).size > logged end)
  end

  test "a busy member's calls go to another", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 2, max: 2, max_in_flight: 1)
    all_ready(pool, 2)
    [busy, _free] = Pool.members(pool)

    blocker =
      Task.async(fn -> Host.call(busy, "debug.sleep", %{"ms" => 2_000}, deadline_ms: 5_000) end)

    assert wait_until(fn -> Host.status(busy).in_flight == 1 end)

    results = for _ <- 1..20, do: call("greet", %{"name" => "x"})
    assert Enum.all?(results, &match?({:ok, %{"body" => "Hello x"}}, &1))
    assert {:ok, _} = Task.await(blocker)
  end

  # A host whose process exits at once: every start fails.
  defp failing_spec(tmp_dir) do
    %{
      executable: System.find_executable("java"),
      args: ["NoSuchMainClass"],
      cd: @root,
      log_path: Path.join(tmp_dir, "host.log")
    }
  end

  test "with no member that can start a call fails once all are unavailable, then at once",
       %{tmp_dir: tmp_dir} do
    start_pool(tmp_dir, min: 2, max: 2, spec: failing_spec(tmp_dir))

    # It waits for the starts, not its whole deadline: three failures each.
    started = now()
    assert {:error, :no_ready_host} = call("greet", %{}, deadline_ms: 20_000)
    assert now() - started < 15_000

    started = now()
    assert {:error, :no_ready_host} = call("greet", %{}, deadline_ms: 20_000)
    assert now() - started < 500
  end

  test "the manager announces the host, and is in the outage group while none can start",
       %{tmp_dir: tmp_dir} do
    scope = __MODULE__.Scope
    start_supervised!(%{id: :pg, start: {:pg, :start_link, [scope]}})
    # The groups with a member.
    groups = fn ->
      for group <- :pg.which_groups(scope), :pg.get_members(scope, group) != [], do: group
    end

    # Nothing runs at min 0: announced, no outage.
    _pool = start_pool(tmp_dir, min: 0, max: 1, scope: scope)
    assert wait_until(fn -> groups.() == [{:host, "p"}] end, 5_000)
    [{manager, _}] = Registry.lookup(@registry, {:manager, "p"})
    assert :pg.get_members(scope, {:host, "p"}) == [manager]

    stop_supervised!({Pool, "p"})
    assert wait_until(fn -> groups.() == [] end, 5_000)

    # Every member unavailable: in an outage.
    spec = %{executable: "/usr/bin/false", args: [], log_path: Path.join(tmp_dir, "host.log")}
    _pool = start_pool(tmp_dir, min: 1, max: 1, spec: spec, scope: scope)

    assert wait_until(fn -> Enum.sort(groups.()) == [{:host, "p"}, {:outage, "p"}] end, 15_000),
           "the pool did not report its outage: #{inspect(groups.())}"
  end

  test "members down between crashes fail a call at once, not at its deadline",
       %{tmp_dir: tmp_dir} do
    spec = %{executable: "/usr/bin/false", args: [], log_path: Path.join(tmp_dir, "host.log")}
    pool = start_pool(tmp_dir, min: 1, max: 1, spec: spec, backoff_min_ms: 10_000)
    assert wait_until(fn -> match?([%{status: :down}], Pool.status(pool)) end, 5_000)

    started = now()
    assert {:error, :no_ready_host} = call("greet", %{}, deadline_ms: 5_000)
    assert now() - started < 500
  end

  test "at min 0 nothing runs until a call, which one start serves", %{tmp_dir: tmp_dir} do
    # Ten calls at once on one member would grow the pool at the default 8.
    pool = start_pool(tmp_dir, min: 0, max: 3, grow_at: 64)
    Process.sleep(300)
    assert Pool.members(pool) == []
    assert Pool.status(pool) == []
    assert %{running: 0, min: 0, catalogue: nil, waiting: 0} = Pool.summary(pool)
    assert Pool.catalogue(pool) == nil

    results =
      1..10
      |> Task.async_stream(fn _ -> call("greet", %{"name" => "x"}, deadline_ms: 30_000) end,
        max_concurrency: 10,
        timeout: 40_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, %{"body" => "Hello x"}}, &1)), inspect(results)
    assert [%{name: "p/1", status: :ready}] = Pool.status(pool)
    assert %{running: 1, waiting: 0, catalogue: [_ | _]} = Pool.summary(pool)
  end

  test "at min 0 the last member stops once idle; the catalogue stays and a call starts another",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 0, max: 1, idle_ms: 300)
    assert {:ok, %{"body" => "Hello x"}} = call("greet", %{"name" => "x"}, deadline_ms: 30_000)
    [first] = Pool.members(pool)

    assert wait_until(fn -> Pool.members(pool) == [] end, 10_000)
    refute Process.alive?(first)
    names = for %{"name" => name} <- Pool.catalogue(pool), do: name
    assert "greet" in names
    # A reload with none running starts none and answers what it served.
    assert {:ok, [_ | _]} = Pool.reload(pool)
    assert Pool.members(pool) == []

    assert {:ok, %{"body" => "Hello y"}} = call("greet", %{"name" => "y"}, deadline_ms: 30_000)
    assert [second] = Pool.members(pool)
    assert second != first
  end

  test "at min 0 a caller gives up at its deadline; the start goes on", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 0, max: 1)

    started = now()
    # Shorter than a JVM start (~0.6 s).
    assert {:error, :no_ready_host} = call("greet", %{}, deadline_ms: 50)
    assert now() - started < 1_000
    assert %{waiting: 0} = Pool.summary(pool)
    assert [%{status: :ready}] = all_ready(pool, 1)
  end

  test "at min 0 a start that fails tells every waiter at once", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 0, max: 1, spec: failing_spec(tmp_dir))

    started = now()

    results =
      1..3
      |> Task.async_stream(fn _ -> call("greet", %{}, deadline_ms: 20_000) end, timeout: 30_000)
      |> Enum.map(fn {:ok, result} -> result end)

    assert results == List.duplicate({:error, :no_ready_host}, 3)
    assert now() - started < 15_000
    # One member for all three, left to retry until the idle sweep stops it.
    assert [%{status: :unavailable}] = Pool.status(pool)
  end

  test "at min 0 a ready member is waited for and handed out", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 0, max: 1)
    assert {:ok, member, left} = Pool.ready_member("p", registry: @registry, deadline_ms: 30_000)
    assert Pool.members(pool) == [member]
    assert left > 0 and left < 30_000
    assert {:error, :not_ready} = Pool.ready_member("q", registry: @registry, deadline_ms: 50)
  end

  test "at min 0 a checkout over HTTP waits for a member", %{tmp_dir: tmp_dir} do
    spec =
      HostSpec.spec(
        native: @native,
        root: @root,
        routes: [@routes],
        log_path: Path.join(tmp_dir, "host.log")
      )
      |> Map.put(:protocol, :http1)

    pool = start_pool(tmp_dir, min: 0, max: 1, spec: spec)
    assert {:ok, %{port: port, left_ms: left} = member} =
             Pool.checkout("p", registry: @registry, deadline_ms: 30_000)

    assert is_integer(port)
    assert left > 0 and left < 30_000
    assert Pool.members(pool) == [member.pid]
    assert :ok = Pool.checkin(member)
  end

  # A member as a caller finds it the moment it starts to stop: still in
  # the registry, it refuses the call unsent (`:host_restarting`, as a
  # draining Host does) and leaves the registry. `endpoint` is nil for a
  # frames member, a map for one serving HTTP.
  defp stopping_member(endpoint) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, _owner} =
          Registry.register(@registry, {:pool, "p"}, {1, :counters.new(1, []), endpoint})

        send(test, :registered)
        stopping_loop()
      end)

    assert_receive :registered
    pid
  end

  defp stopping_loop do
    receive do
      {:"$gen_call", from, request} when request == :begin_http or elem(request, 0) == :call ->
        Registry.unregister(@registry, {:pool, "p"})
        GenServer.reply(from, {:error, :host_restarting})
        stopping_loop()
    end
  end

  test "a call whose only member was stopping waits for another, at min 0",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 0, max: 1)
    stopping = stopping_member(nil)

    assert {:ok, %{"body" => "Hello x"}} = call("greet", %{"name" => "x"}, deadline_ms: 30_000)
    assert Registry.lookup(@registry, {:pool, "p"}) |> Enum.map(&elem(&1, 0)) == Pool.members(pool)
    Process.exit(stopping, :kill)
  end

  test "at min 0 a call made as the last member retires waits for the next", %{tmp_dir: tmp_dir} do
    # Idle 50 ms: calls spaced around it often land while the lone member
    # is being retired, between its drain and its stop.
    _pool = start_pool(tmp_dir, min: 0, max: 1, idle_ms: 50)

    results =
      for i <- 1..30 do
        Process.sleep(35 + rem(i * 7, 40))
        call("greet", %{"name" => "x"}, deadline_ms: 30_000)
      end

    failed = Enum.reject(results, &match?({:ok, %{"body" => "Hello x"}}, &1))
    assert failed == [], "#{length(failed)} of 30 failed: #{inspect(Enum.uniq(failed))}"
  end

  test "a checkout over HTTP whose only member was stopping waits for another",
       %{tmp_dir: tmp_dir} do
    spec =
      HostSpec.spec(
        native: @native,
        root: @root,
        routes: [@routes],
        log_path: Path.join(tmp_dir, "host.log")
      )
      |> Map.put(:protocol, :http1)

    pool = start_pool(tmp_dir, min: 0, max: 1, spec: spec)
    stopping = stopping_member(%{port: 1, protocols: [:http1], token: "t", cert: nil})

    assert {:ok, %{pid: pid} = member} =
             Pool.checkout("p", registry: @registry, deadline_ms: 30_000)

    assert Pool.members(pool) == [pid]
    assert :ok = Pool.checkin(member)
    Process.exit(stopping, :kill)
  end

  test "a restart drains: the call in flight is answered first", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 1)
    [%{os_pid: old}] = all_ready(pool, 1)
    [member] = Pool.members(pool)

    slow = Task.async(fn -> Host.call(member, "debug.sleep", %{"ms" => 800}) end)
    assert wait_until(fn -> Host.status(member).in_flight == 1 end)
    assert :ok = Host.restart(member)
    assert {:error, :host_restarting} = Host.call(member, "greet", %{})

    assert {:ok, %{"body" => "slept"}} = Task.await(slow)
    [%{os_pid: new, failures: 0}] = all_ready(pool, 1)
    assert new != old
  end

  test "a lone member's rolling restart is served by one more, stopped after",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 2)
    [%{os_pid: old}] = all_ready(pool, 1)
    [member] = Pool.members(pool)

    tasks = load(4, "debug.sleep", %{"ms" => 10})
    assert :ok = Pool.rolling_restart(pool, timeout_ms: 60_000)
    results = stop_load(tasks)

    assert results != []

    assert Enum.all?(results, &match?({:ok, _}, &1)),
           inspect(Enum.reject(results, &match?({:ok, _}, &1)))

    # The extra member drains and stops; the lone one has a new process.
    assert wait_until(fn -> Pool.members(pool) == [member] end)
    assert [%{os_pid: new, name: "p/1"}] = all_ready(pool, 1)
    assert new != old
  end

  test "a rolling restart replaces every member without failing a call", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 3, max: 3)
    before = pool |> all_ready(3) |> Enum.map(& &1.os_pid)

    tasks = load(6, "debug.sleep", %{"ms" => 10})
    assert :ok = Pool.rolling_restart(pool, timeout_ms: 60_000)
    results = stop_load(tasks)

    assert results != []

    assert Enum.all?(results, &match?({:ok, _}, &1)),
           inspect(Enum.reject(results, &match?({:ok, _}, &1)))

    after_restart = pool |> all_ready(3)
    assert Enum.all?(after_restart, &(&1.failures == 0))
    assert MapSet.disjoint?(MapSet.new(before), MapSet.new(Enum.map(after_restart, & &1.os_pid)))
  end

  # Members beyond `min` without load to grow them.
  defp add_members(pool, n) do
    {_id, manager, _type, _modules} =
      pool |> Supervisor.which_children() |> List.keyfind(:manager, 0)

    for _ <- 1..n do
      assert {:ok, pid} = Manager.add(manager)
      pid
    end
  end

  test "members beyond min stop once idle, one at a time, and min stays",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 3, idle_ms: 1_000)
    all_ready(pool, 1)
    add_members(pool, 2)
    all_ready(pool, 3)

    assert %{running: 3, min: 1, max: 3, idle_ms: 1_000, members: members} = Pool.summary(pool)
    assert Enum.map(members, & &1.slot) == [1, 2, 3]
    assert Enum.all?(members, &(is_integer(&1.idle_ms) and &1.idle_ms >= 0))

    # Never two retired at once: the count goes 3, 2, 1.
    counts =
      Stream.repeatedly(fn ->
        Process.sleep(25)
        length(Pool.members(pool))
      end)
      |> Enum.take_while(&(&1 > 1))

    # The first sweep may come before the first look, so 3 may be missed;
    # 2 never is, as one retirement waits for the other.
    assert Enum.dedup(counts) in [[3, 2], [2]], inspect(counts)
    assert [%{status: :ready}] = all_ready(pool, 1)

    # It stays at min.
    Process.sleep(1_500)
    assert %{running: 1} = Pool.summary(pool)
    assert {:ok, %{"body" => _pid}} = call("debug.pid", %{})
  end

  test "a member in use is not stopped; once the load ends the pool shrinks to min",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 3, idle_ms: 1_000)
    all_ready(pool, 1)
    add_members(pool, 2)
    all_ready(pool, 3)

    tasks = load(6, "debug.sleep", %{"ms" => 10})
    Process.sleep(2_500)
    assert length(Pool.members(pool)) == 3
    results = stop_load(tasks)

    assert Enum.all?(results, &match?({:ok, _}, &1)),
           inspect(Enum.reject(results, &match?({:ok, _}, &1)))

    assert wait_until(fn -> length(Pool.members(pool)) == 1 end, 10_000)
    assert %{running: 1, members: [%{status: :ready}]} = Pool.summary(pool)
  end

  test "an idle member is not stopped while the one to serve instead still starts",
       %{tmp_dir: tmp_dir} do
    # A start (~0.6 s) is shorter than the idle time, so only the first
    # member is idle by then; it must wait for the new one to be ready.
    pool = start_pool(tmp_dir, min: 1, max: 2, idle_ms: 1_500)
    all_ready(pool, 1)
    [first] = Pool.members(pool)
    Process.sleep(1_700)
    add_members(pool, 1)

    # Until the pool is back to one member, one is always ready.
    ready_counts =
      Stream.repeatedly(fn ->
        Process.sleep(10)
        {length(Registry.lookup(@registry, {:pool, "p"})), length(Pool.members(pool))}
      end)
      |> Enum.take_while(fn {_ready, running} -> running > 1 end)

    assert Enum.all?(ready_counts, fn {ready, _running} -> ready >= 1 end), inspect(ready_counts)
    # The longest idle went, once the new one was ready.
    assert [other] = Pool.members(pool)
    assert other != first
    assert [%{status: :ready}] = all_ready(pool, 1)
  end

  test "a member is not stopped as idle while it starts", %{tmp_dir: tmp_dir} do
    # A start (~0.6 s) takes longer than the idle time.
    pool = start_pool(tmp_dir, min: 1, max: 2, idle_ms: 300)
    all_ready(pool, 1)
    [first] = Pool.members(pool)
    [extra] = add_members(pool, 1)

    # The new member gets ready and stays; the older, idle one goes.
    assert wait_until(fn -> Pool.members(pool) == [extra] end, 10_000),
           inspect(Pool.members(pool))

    refute Process.alive?(first)
    assert [%{status: :ready}] = all_ready(pool, 1)
  end

  test "a member whose process dies while it is retired stops", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 2)
    all_ready(pool, 1)
    [first] = Pool.members(pool)
    [extra] = add_members(pool, 1)
    all_ready(pool, 2)
    %{os_pid: os_pid} = Host.status(extra)
    ref = Process.monitor(extra)

    # A call in flight keeps it draining; then its process dies.
    call =
      Task.async(fn ->
        Host.call(extra, "debug.sleep", %{"ms" => 10_000}, deadline_ms: 20_000)
      end)

    assert wait_until(fn -> Host.status(extra).in_flight == 1 end, 5_000)
    assert :ok = Host.retire(extra)
    {_, 0} = System.cmd("kill", ["-KILL", "#{os_pid}"])

    assert_receive {:DOWN, ^ref, :process, ^extra, :normal}, 10_000
    assert {:error, :host_down} = Task.await(call, 20_000)
    # Stopped, not started again: the manager's :DOWN ends a retirement.
    assert Pool.members(pool) == [first]
  end

  test "a rolling restart passes over a member the sweep stopped meanwhile",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 3)
    all_ready(pool, 1)
    [_two, three] = add_members(pool, 2)
    all_ready(pool, 3)

    # Stopped while the restart works on the first two (~0.6 s each).
    Task.start(fn ->
      Process.sleep(200)
      Host.retire(three)
    end)

    assert :ok = Pool.rolling_restart(pool, timeout_ms: 60_000)
    refute Process.alive?(three)
    assert length(all_ready(pool, 2)) == 2
  end

  # How many members ran, sampled every 25 ms until `fun` is true.
  defp counts_until(pool, fun, timeout) do
    deadline = now() + timeout

    Stream.repeatedly(fn ->
      Process.sleep(25)
      length(Pool.members(pool))
    end)
    |> Enum.reduce_while([], fn count, counts ->
      counts = [count | counts]
      if fun.(count) or now() >= deadline, do: {:halt, counts}, else: {:cont, counts}
    end)
    |> Enum.reverse()
  end

  test "under load the pool grows one member at a time up to max, and shrinks after",
       %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 3, grow_at: 2, idle_ms: 500)
    all_ready(pool, 1)

    log =
      capture_log([level: :warning], fn ->
        tasks = load(9, "debug.sleep", %{"ms" => 100})
        # One start at a time: from the 1 before the load, then 2, then 3,
        # never a jump.
        counts = [1 | counts_until(pool, &(&1 == 3), 20_000)]
        assert Enum.dedup(counts) == [1, 2, 3], inspect(Enum.dedup(counts))
        all_ready(pool, 3)
        # At max, still saturated: warned, not grown.
        Process.sleep(500)
        assert length(Pool.members(pool)) == 3
        results = stop_load(tasks)

        assert Enum.all?(results, &match?({:ok, _}, &1)),
               inspect(Enum.reject(results, &match?({:ok, _}, &1)))
      end)

    assert log =~ "3 (max) run; not growing"
    assert %{grow_at: 2} = Pool.summary(pool)
    assert wait_until(fn -> length(Pool.members(pool)) == 1 end, 10_000)
  end

  test "load below grow_at on a member does not grow the pool", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 3, grow_at: 4)
    all_ready(pool, 1)

    tasks = load(2, "debug.sleep", %{"ms" => 50})
    Process.sleep(1_500)
    assert length(Pool.members(pool)) == 1
    assert Enum.all?(stop_load(tasks), &match?({:ok, _}, &1))
  end

  test "a member already starting holds growth back", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 3, grow_at: 2)
    all_ready(pool, 1)
    [extra] = add_members(pool, 1)

    tasks = load(6, "debug.sleep", %{"ms" => 100})

    # While the extra member starts, the saturated one does not start a third.
    counts = counts_until(pool, fn _ -> Host.status(extra).status == :ready end, 20_000)
    assert Enum.max(counts) <= 2, inspect(Enum.dedup(counts))
    assert Host.status(extra).status == :ready
    assert Enum.all?(stop_load(tasks), &match?({:ok, _}, &1))
  end

  test "calls over HTTP count toward grow_at", %{tmp_dir: tmp_dir} do
    spec =
      HostSpec.spec(
        native: @native,
        root: @root,
        routes: [@routes],
        log_path: Path.join(tmp_dir, "host.log")
      )
      |> Map.put(:protocol, :http1)

    pool = start_pool(tmp_dir, min: 1, max: 2, grow_at: 2, spec: spec)
    all_ready(pool, 1)
    [lone] = Pool.members(pool)

    held =
      for _ <- 1..2 do
        assert {:ok, %{pid: ^lone} = member} = Pool.checkout("p", registry: @registry)
        member
      end

    assert wait_until(fn -> length(Pool.members(pool)) == 2 end, 10_000)
    Enum.each(held, &Pool.checkin/1)
  end

  test "growth goes on when the member started to grow crashes", %{tmp_dir: tmp_dir} do
    pool = start_pool(tmp_dir, min: 1, max: 2, grow_at: 2)
    all_ready(pool, 1)
    [first] = Pool.members(pool)

    tasks = load(6, "debug.sleep", %{"ms" => 100})
    assert wait_until(fn -> length(Pool.members(pool)) == 2 end, 10_000)
    [grown] = Pool.members(pool) -- [first]
    Process.exit(grown, :kill)

    # The load never drops, so no member crosses grow_at again: the
    # manager's :DOWN and retry find it saturated and start another.
    assert wait_until(
             fn -> match?([_, _], Pool.members(pool)) and grown not in Pool.members(pool) end,
             10_000
           )

    stop_load(tasks)
  end
end
