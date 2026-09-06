defmodule ReactiveProxy.Observatory.ProcessTreeTest do
  @moduledoc """
  Reading the process tree behind a running test, so an abort can actually
  stop it.

  The tests spawn real processes: the thing under test is what `/proc` says
  about them, and a mock would only assert the shape this module already
  assumes.
  """
  use ExUnit.Case, async: true

  # The module reads `/proc` and the runner is spawned through `setsid`,
  # neither of which macOS has. Production runs in a Linux container; on a
  # developer Mac these tests are skipped rather than failing.
  if not File.exists?("/proc/self/stat") do
    @moduletag skip: "requires /proc (Linux)"
  end

  alias ReactiveProxy.Observatory.ProcessTree
  alias ReactiveProxy.Observatory.TestWorker

  defp spawn_sleeper(command) do
    port = Port.open({:spawn, command}, [:binary, :exit_status])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    # Give the shell a moment to fork its child.
    Process.sleep(200)
    {port, os_pid}
  end

  # Kill through /bin/sh: `kill` is a builtin there even in images that ship
  # no kill binary — the very defect this module exists to fix.
  defp reap(port, os_pid) do
    targets = ProcessTree.kill_targets(os_pid, 0)
    args = Enum.map_join(targets, " ", &Integer.to_string/1)
    System.cmd("/bin/sh", ["-c", "kill -KILL #{args} 2>/dev/null || true"])
    if Port.info(port), do: Port.close(port)
  end

  describe "pgid_of/1" do
    test "reads this process's own group" do
      own = :os.getpid() |> List.to_integer()

      assert is_integer(ProcessTree.pgid_of(own))
      assert ProcessTree.pgid_of(own) > 0
    end

    test "a process that is gone reads as nil, not a crash" do
      # PID 2^22 is above the default pid_max; nothing can be using it.
      assert ProcessTree.pgid_of(4_194_304) == nil
    end
  end

  describe "the stat parser" do
    test "survives an executable name containing spaces and brackets" do
      # ⚠️ /proc/<pid>/stat cannot be split on whitespace: comm is arbitrary.
      stat = "1234 (mix run (weird) name) S 100 4321 4321 0 -1 4194304 103"

      assert ["1234 (mix run (weird) name", rest] = ProcessTree.split_after_comm(stat)
      assert ["S", "100", "4321" | _] = String.split(rest, " ", trim: true)
    end
  end

  describe "children_of/1" do
    test "finds the child a shell forked" do
      {port, os_pid} = spawn_sleeper("/bin/sh -c 'sleep 30 # reactive-proxy-process-tree-test'")
      on_exit(fn -> reap(port, os_pid) end)

      children = ProcessTree.children_of(os_pid)

      assert is_list(children)
      # A shell running a single command may exec it directly (no child) or
      # fork; both are correct, so only the shape is asserted here — the
      # kill_targets test covers what matters.
      assert Enum.all?(children, &is_integer/1)
    end

    test "a process that is gone has no children" do
      assert ProcessTree.children_of(4_194_304) == []
    end
  end

  describe "kill_targets/2" do
    test "always includes the port process itself" do
      {port, os_pid} = spawn_sleeper("/bin/sh -c 'sleep 30 # reactive-proxy-process-tree-test'")
      on_exit(fn -> reap(port, os_pid) end)

      assert os_pid in ProcessTree.kill_targets(os_pid)
    end

    test "NEVER returns our own process group" do
      # A child that did not call setsid() shares the BEAM's group; signalling
      # that group would kill the application itself.
      {port, os_pid} = spawn_sleeper("/bin/sh -c 'sleep 30 # reactive-proxy-process-tree-test'")
      on_exit(fn -> reap(port, os_pid) end)

      own_pgid = ProcessTree.pgid_of(:os.getpid() |> List.to_integer())

      refute -own_pgid in ProcessTree.kill_targets(os_pid, own_pgid)
      refute own_pgid in ProcessTree.kill_targets(os_pid, own_pgid)
    end

    test "a setsid child's own group IS returned, negated" do
      {port, os_pid} =
        spawn_sleeper(
          "/usr/bin/setsid --wait /bin/sh -c 'sleep 30 # reactive-proxy-process-tree-test'"
        )

      on_exit(fn -> reap(port, os_pid) end)

      targets = ProcessTree.kill_targets(os_pid, 999_999)
      groups = Enum.filter(targets, &(&1 < 0))

      # setsid puts the runner in a session of its own; that group is what has
      # to be signalled, because the port's own pid is only the waiter.
      assert groups != [], "no process group found for a setsid child: #{inspect(targets)}"
    end

    test "a dead process yields only itself" do
      assert ProcessTree.kill_targets(4_194_304, 999_999) == [4_194_304]
    end
  end

  describe "TestWorker.kill_port_process/1 (the path that failed silently)" do
    test "a setsid child really dies" do
      # This is what a runner is: setsid --wait around a shell script. The old
      # code shelled out to a `kill` binary that does not exist in the image
      # and signalled the waiter's pid rather than the child's group, so the
      # process survived every abort, sentinel and timeout.
      {port, os_pid} =
        spawn_sleeper(
          "/usr/bin/setsid --wait /bin/sh -c 'sleep 60 # reactive-proxy-process-tree-test'"
        )

      on_exit(fn -> reap(port, os_pid) end)

      [child] = ProcessTree.children_of(os_pid)
      assert ProcessTree.alive?(child), "the child should be running before the kill"

      TestWorker.kill_port_process(port)

      assert eventually(fn -> not ProcessTree.alive?(child) end),
             "the runner survived the kill — an aborted run would keep running"
    end

    test "killing a process that already exited is not an error" do
      {port, os_pid} = spawn_sleeper("/bin/sh -c 'exit 0'")
      Process.sleep(200)

      TestWorker.kill_port_process(port)

      refute ProcessTree.alive?(os_pid)
    end
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(100) && eventually(fun, attempts - 1)
    end
  end

  describe "alive?/1" do
    test "a running process is alive" do
      assert ProcessTree.alive?(:os.getpid() |> List.to_integer())
    end

    test "a pid that never existed is not" do
      refute ProcessTree.alive?(4_194_304)
    end

    test "⚠️ a zombie is NOT alive" do
      # /proc/<pid>/stat outlives the process until its parent reaps it, so a
      # plain existence check reports a killed runner as still running.
      port = Port.open({:spawn, "/bin/sh -c 'sleep 60 # zombie-check'"}, [:binary, :exit_status])
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      Process.sleep(200)

      System.cmd("/bin/sh", ["-c", "kill -KILL #{os_pid}"], stderr_to_stdout: true)

      # Poll for the window where the process is dead but not yet reaped; if
      # it is reaped immediately the pid is simply gone, which alive? also
      # reports as false.
      assert eventually(fn -> not ProcessTree.alive?(os_pid) end)
      if Port.info(port), do: Port.close(port)
    end
  end
end
