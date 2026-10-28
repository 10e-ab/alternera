defmodule AlterneraProxy.Observatory.ProcessTreeTest do
  @moduledoc """
  Reading the process tree behind a running test, so an abort can actually
  stop it.

  The tests spawn real processes: the thing under test is what the operating
  system says about them, and a mock would only assert the shape this module
  already assumes. They run on Linux (`/proc`) and macOS (`ps` + `pgrep`)
  alike; the only platform seam is how a child is put in a session of its
  own, see `in_own_session/1`.
  """
  use ExUnit.Case, async: true

  # The module reads `/proc` and the runner is spawned through `setsid`,
  # neither of which macOS has. Production runs in a Linux container; on a
  # developer Mac these tests are skipped rather than failing.
  if not File.exists?("/proc/self/stat") do
    @moduletag skip: "requires /proc (Linux)"
  end

  alias AlterneraProxy.Observatory.ProcessTree
  alias AlterneraProxy.Observatory.TestWorker

  # No pid this large can exist on either platform (Linux pid_max defaults to
  # 4194304 exclusive; macOS refuses anything past 99998 outright).
  @gone_pid 4_194_304

  defp spawn_sleeper(command) do
    port = Port.open({:spawn, command}, [:binary, :exit_status])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  # Wait for the spawned command to fork, then return its children. A fixed
  # sleep is not enough: on a loaded CI runner the fork can land well after
  # any delay worth hard-coding, and the test then sees no child at all.
  defp await_children(os_pid) do
    assert eventually(fn -> ProcessTree.children_of(os_pid) != [] end),
           "pid #{os_pid} forked no child within 5s"

    ProcessTree.children_of(os_pid)
  end

  # A runner is spawned in a session of its own: `setsid --wait` where
  # util-linux provides it, otherwise a perl one-liner that calls setsid(2)
  # and waits for the child. Both give the shape that matters — the port's
  # pid is a waiter, and the work happens in a process group that is not
  # the BEAM's.
  defp in_own_session(sh_command) do
    case System.find_executable("setsid") do
      nil ->
        "perl -e 'use POSIX qw(setsid); setsid(); " <>
          "system(\"/bin/sh\", \"-c\", $ARGV[0]); exit($? >> 8)' '#{sh_command}'"

      setsid ->
        "#{setsid} --wait /bin/sh -c '#{sh_command}'"
    end
  end

  # Kill through /bin/sh: `kill` is a builtin there even in images that ship
  # no kill binary — the very defect this module exists to fix. The REAL own
  # group is passed: naming it as 0 would turn a same-group child into a
  # negated BEAM group and kill the test VM.
  defp reap(port, os_pid) do
    targets = ProcessTree.kill_targets(os_pid)
    args = Enum.map_join(targets, " ", &Integer.to_string/1)
    System.cmd("/bin/sh", ["-c", "kill -KILL #{args} 2>/dev/null || true"])
    if Port.info(port), do: Port.close(port)
  end

  defp own_pgid, do: ProcessTree.pgid_of(:os.getpid() |> List.to_integer())

  describe "pgid_of/1" do
    test "reads this process's own group" do
      own = :os.getpid() |> List.to_integer()

      assert is_integer(ProcessTree.pgid_of(own))
      assert ProcessTree.pgid_of(own) > 0
    end

    test "a process that is gone reads as nil, not a crash" do
      assert ProcessTree.pgid_of(@gone_pid) == nil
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
      # Two commands, so the shell has to fork rather than exec the first.
      {port, os_pid} =
        spawn_sleeper(
          "/bin/sh -c '/bin/sh -c \"sleep 30 # alternera-proxy-process-tree-test\"; true'"
        )

      on_exit(fn -> reap(port, os_pid) end)

      assert [child] = await_children(os_pid)
      assert is_integer(child) and child != os_pid
    end

    test "a process that is gone has no children" do
      assert ProcessTree.children_of(@gone_pid) == []
    end
  end

  describe "kill_targets/2" do
    test "always includes the port process itself" do
      {port, os_pid} = spawn_sleeper("/bin/sh -c 'sleep 30 # alternera-proxy-process-tree-test'")
      on_exit(fn -> reap(port, os_pid) end)

      assert os_pid in ProcessTree.kill_targets(os_pid)
    end

    test "NEVER returns our own process group" do
      # A child that did not call setsid() shares the BEAM's group; signalling
      # that group would kill the application itself.
      {port, os_pid} =
        spawn_sleeper(
          "/bin/sh -c '/bin/sh -c \"sleep 30 # alternera-proxy-process-tree-test\"; true'"
        )

      on_exit(fn -> reap(port, os_pid) end)
      await_children(os_pid)

      own = own_pgid()

      refute -own in ProcessTree.kill_targets(os_pid, own)
      refute own in ProcessTree.kill_targets(os_pid, own)
    end

    test "a child in the protected group is named explicitly, with its whole subtree" do
      # ERTS gives a port's process a group of its own, so a runner spawned
      # without setsid is normally still a group of its own. The guard must
      # hold anyway: declare the runner's group protected, and every process
      # below it has to be listed one by one, with no group among them.
      {port, os_pid} =
        spawn_sleeper(
          "/bin/sh -c '/bin/sh -c \"sleep 30 # alternera-proxy-process-tree-test\"; true'"
        )

      on_exit(fn -> reap(port, os_pid) end)
      await_children(os_pid)

      # Descendants first: a grandchild forked between the two reads then
      # lands in the targets too, never in descendants alone.
      protected = ProcessTree.pgid_of(os_pid)
      descendants = ProcessTree.descendants_of(os_pid)
      targets = ProcessTree.kill_targets(os_pid, protected)

      assert descendants != [], "the outer shell should have forked a child"
      assert Enum.all?(targets, &(&1 > 0)), "no group may be signalled: #{inspect(targets)}"

      assert Enum.all?(descendants, &(&1 in targets)),
             "missing: #{inspect(descendants -- targets)}"

      # And naming them is enough: signalling exactly those pids, never a
      # group, takes the whole subtree down.
      args = Enum.map_join(targets, " ", &Integer.to_string/1)
      System.cmd("/bin/sh", ["-c", "kill -KILL #{args} 2>/dev/null || true"])

      assert eventually(fn -> Enum.all?(descendants, &(not ProcessTree.alive?(&1))) end),
             "a process below the runner survived being named explicitly"
    end

    test "a child in a session of its own IS returned as its group, negated" do
      {port, os_pid} =
        spawn_sleeper(in_own_session("sleep 30 # alternera-proxy-process-tree-test"))

      on_exit(fn -> reap(port, os_pid) end)

      # setsid puts the runner in a session of its own; that group is what has
      # to be signalled, because the port's own pid may only be the waiter.
      # Polled: the child has to fork and call setsid(2) before it shows.
      setsid_groups = fn ->
        ProcessTree.kill_targets(os_pid, own_pgid()) |> Enum.filter(&(&1 < 0))
      end

      assert eventually(fn -> setsid_groups.() != [] end),
             "no process group found for a setsid child: " <>
               inspect(ProcessTree.kill_targets(os_pid, own_pgid()))

      groups = setsid_groups.()
      refute -own_pgid() in groups
    end

    test "a dead process yields only itself" do
      assert ProcessTree.kill_targets(@gone_pid, 999_999) == [@gone_pid]
    end
  end

  describe "TestWorker.kill_port_process/1 (the path that failed silently)" do
    test "a child in its own session really dies" do
      # This is what a runner is: a waiter around a shell script in a session
      # of its own. The old code shelled out to a `kill` binary that does not
      # exist in the image and signalled the waiter's pid rather than the
      # child's group, so the process survived every abort, sentinel and
      # timeout.
      {port, os_pid} =
        spawn_sleeper(in_own_session("sleep 60 # alternera-proxy-process-tree-test"))

      on_exit(fn -> reap(port, os_pid) end)

      [child] = await_children(os_pid)
      assert ProcessTree.alive?(child), "the child should be running before the kill"

      TestWorker.kill_port_process(port)

      assert eventually(fn -> not ProcessTree.alive?(child) end),
             "the runner survived the kill — an aborted run would keep running"
    end

    test "a runner spawned without setsid really dies, descendants included" do
      # The no-setsid shape (macOS, or a Linux host without util-linux): the
      # runner is spawned directly, and the kill must still reach everything
      # below it.
      {port, os_pid} =
        spawn_sleeper(
          "/bin/sh -c '/bin/sh -c \"sleep 60 # alternera-proxy-process-tree-test\"; true'"
        )

      on_exit(fn -> reap(port, os_pid) end)
      await_children(os_pid)

      descendants = ProcessTree.descendants_of(os_pid)
      assert descendants != []
      assert Enum.all?(descendants, &ProcessTree.alive?/1)

      TestWorker.kill_port_process(port)

      assert eventually(fn -> Enum.all?(descendants, &(not ProcessTree.alive?(&1))) end),
             "a process below the runner survived the kill"
    end

    test "killing a process that already exited is not an error" do
      # Not spawn_sleeper/1: a process that exits at once can be gone before
      # its pid is even read, and then there is no pid to assert on. Wait for
      # the exit instead — the kill must be harmless either way.
      port = Port.open({:spawn, "/bin/sh -c 'exit 0'"}, [:binary, :exit_status])

      os_pid =
        case Port.info(port, :os_pid) do
          {:os_pid, pid} -> pid
          nil -> nil
        end

      assert_receive {^port, {:exit_status, 0}}, 5_000

      TestWorker.kill_port_process(port)

      if os_pid, do: refute(ProcessTree.alive?(os_pid))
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
      refute ProcessTree.alive?(@gone_pid)
    end

    test "⚠️ a zombie is NOT alive" do
      # A killed process lingers as a zombie until its parent reaps it, so a
      # plain existence check reports a killed runner as still running. The
      # parent here is a perl process that forks and never waits, so the
      # zombie stays for as long as the test needs it (a shell parent would
      # reap it on SIGCHLD).
      {port, os_pid} =
        spawn_sleeper(
          ~S|perl -e 'my $p = fork; if (!$p) { exec "sleep", "60" } sleep 60 # zombie-check'|
        )

      on_exit(fn -> reap(port, os_pid) end)

      [child] = await_children(os_pid)
      assert ProcessTree.alive?(child)

      System.cmd("/bin/sh", ["-c", "kill -KILL #{child}"], stderr_to_stdout: true)

      # Still listed (its parent has not reaped it), but dead all the same.
      assert eventually(fn -> ProcessTree.state_of(child) in [nil, "Z"] end)
      refute ProcessTree.alive?(child)
    end
  end
end
