defmodule AlterneraProxy.Telemetry.InstanceHealthTest do
  # Not async: `socket_ports/0` counts every open port in the VM, so a
  # concurrent test file opening or closing a socket would move the number
  # between this test's two reads. Necessary but not sufficient — the
  # application's own listeners and database connections come and go too; see
  # the retry in the socket_ports test.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.MemoryPressure
  alias AlterneraProxy.Telemetry.InstanceHealth

  test "enable_scheduler_wall_time is idempotent" do
    assert :ok = InstanceHealth.enable_scheduler_wall_time()
    assert :ok = InstanceHealth.enable_scheduler_wall_time()
  end

  test "sample_cpu with no baseline returns no sample but a baseline" do
    :ok = InstanceHealth.enable_scheduler_wall_time()

    {sample, prev} = InstanceHealth.sample_cpu(nil)

    assert sample == nil
    assert is_list(prev)
    assert prev != []
  end

  test "sample_cpu against a baseline returns three class percentages" do
    :ok = InstanceHealth.enable_scheduler_wall_time()

    {nil, prev} = InstanceHealth.sample_cpu(nil)

    Process.sleep(50)

    {sample, prev2} = InstanceHealth.sample_cpu(prev)

    assert is_map(sample)
    assert Map.keys(sample) |> Enum.sort() == [:dirty_cpu, :dirty_io, :normal]

    for key <- [:normal, :dirty_cpu, :dirty_io] do
      value = Map.fetch!(sample, key)
      assert is_float(value), "#{key} should be a float, got: #{inspect(value)}"
      assert value >= 0.0, "#{key} should be >= 0.0, got: #{inspect(value)}"
      assert value <= 100.0, "#{key} should be <= 100.0, got: #{inspect(value)}"
    end

    assert is_list(prev2)
  end

  test "sample_cpu with a zero delta returns no sample" do
    :ok = InstanceHealth.enable_scheduler_wall_time()

    # Build the zero-delta case deterministically: read the wall-time counters
    # ourselves and hand them straight back as the baseline. Whatever tiny
    # amount of time passes, the guarantee under test is that a zero (or
    # near-zero) delta can never produce a divide-by-zero, an exception, or a
    # NaN/Infinity percentage — it must degrade to either "no sample" or an
    # all-zero sample.
    prev = Enum.sort(:erlang.statistics(:scheduler_wall_time_all))

    # Hand the SAME reading in as both the baseline and the current sample, so
    # the delta is exactly zero rather than merely small — the interesting case
    # is the division, and a few microseconds of real elapsed time would hide
    # it behind a legitimate percentage.
    case InstanceHealth.sample_cpu(prev, prev) do
      {nil, _prev2} ->
        assert true

      {sample, _prev2} ->
        for key <- [:normal, :dirty_cpu, :dirty_io] do
          value = Map.fetch!(sample, key)
          assert is_float(value), "#{key} should be a float, got: #{inspect(value)}"
          assert value == 0.0, "#{key} should be 0.0 for a zero delta, got: #{inspect(value)}"
        end
    end
  end

  test "sample_load returns a shape or nil" do
    # Never assert an actual load value — the number depends on whatever else
    # the machine is doing.
    case InstanceHealth.sample_load() do
      nil ->
        assert true

      %{load_per_core: load_per_core, cpu_count: cpu_count} = load ->
        assert map_size(load) == 2
        assert is_float(load_per_core)
        assert load_per_core >= 0.0
        assert is_integer(cpu_count)
        assert cpu_count > 0
    end
  end

  test "sample_memory returns positive byte counts" do
    memory = InstanceHealth.sample_memory()

    assert is_map(memory)

    for key <- [:total, :processes, :binary, :ets] do
      value = Map.fetch!(memory, key)
      assert is_integer(value), "#{key} should be an integer, got: #{inspect(value)}"
      assert value > 0, "#{key} should be > 0, got: #{inspect(value)}"
    end
  end

  test "sample_reductions with no baseline returns no delta but a baseline" do
    assert {0, current} = InstanceHealth.sample_reductions(nil)
    assert is_integer(current) and current > 0
  end

  test "sample_reductions against a baseline returns what ran since it" do
    {0, prev} = InstanceHealth.sample_reductions(nil)
    _ = Enum.reduce(1..10_000, 0, &(&1 + &2))

    {delta, current} = InstanceHealth.sample_reductions(prev)

    assert delta > 0
    assert current == prev + delta
  end

  test "sample_counts returns counts within limits" do
    counts = InstanceHealth.sample_counts()

    assert is_map(counts)

    for key <- [:port_count, :port_limit, :process_count, :process_limit] do
      value = Map.fetch!(counts, key)
      assert is_integer(value), "#{key} should be an integer, got: #{inspect(value)}"
      assert value > 0, "#{key} should be > 0, got: #{inspect(value)}"
    end

    assert counts.port_count <= counts.port_limit
    assert counts.process_count <= counts.process_limit
  end

  test "socket_ports counts an opened listen socket" do
    # The count is VM-wide, and `async: false` stops other tests, not the
    # application: a listener or a database connection opening or closing
    # between the two reads shifts the figure and the delta comes out as 0 or
    # 2 (seen in CI). Retry until one attempt reads an undisturbed pair — the
    # assertion is still the exact delta, just not hostage to a single sample.
    assert Enum.any?(1..20, fn _ ->
             before = InstanceHealth.socket_ports()
             {:ok, listen_socket} = :gen_tcp.listen(0, [])
             after_open = InstanceHealth.socket_ports()
             :gen_tcp.close(listen_socket)

             after_open == before + 1
           end),
           "socket_ports never counted the socket this test opened"
  end

  describe "memory_ceiling/1" do
    setup do
      root =
        Path.join(
          System.tmp_dir!(),
          "instance_health_cgroup_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      %{root: root}
    end

    test "reads a numeric cgroup v2 memory.max as a container ceiling", %{root: root} do
      File.write!(Path.join(root, "memory.max"), "1073741824\n")

      assert InstanceHealth.memory_ceiling(root) == {1_073_741_824, :container}
    end

    test "falls back to the host total when cgroup v2 memory.max is 'max'", %{root: root} do
      File.write!(Path.join(root, "memory.max"), "max\n")

      assert InstanceHealth.memory_ceiling(root) == expected_host()
    end

    test "reads a numeric cgroup v1 memory.limit_in_bytes as a container ceiling", %{root: root} do
      File.mkdir_p!(Path.join(root, "memory"))
      File.write!(Path.join(root, "memory/memory.limit_in_bytes"), "536870912\n")

      assert InstanceHealth.memory_ceiling(root) == {536_870_912, :container}
    end

    test "treats the cgroup v1 unlimited sentinel as no container limit", %{root: root} do
      File.mkdir_p!(Path.join(root, "memory"))
      File.write!(Path.join(root, "memory/memory.limit_in_bytes"), "9223372036854771712\n")

      assert InstanceHealth.memory_ceiling(root) == expected_host()
    end

    test "falls back to the host total when no cgroup files exist", %{root: root} do
      assert InstanceHealth.memory_ceiling(root) == expected_host()
    end
  end

  # MemoryPressure.read_system_memory/0 returns {free, total}, and its
  # pre-first-poll value is the {0, 0} sentinel. A {0, 0} means "not measured" —
  # never "no RAM" — so when the total reads 0 there is no host ceiling to
  # report and the expected answer is nil rather than {0, :host}.
  defp expected_host do
    case elem(MemoryPressure.read_system_memory(), 1) do
      0 -> nil
      host_total -> {host_total, :host}
    end
  end
end
