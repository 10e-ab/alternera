defmodule AlterneraProxy.Testing.LoadTestProbe do
  @moduledoc """
  One read-only snapshot of what a load test needs to see *inside* the proxy
  node: memory by allocator class, the deepest mailboxes, the largest process
  heaps, the recording buffers and the live connection count.

  Called over RPC by `load_test/support/proxy_sampler.exs`, once per sampling
  interval, for the length of a scenario's proxy phase. It lives in `lib/`
  rather than in the load test because a closure defined in an `.exs` script
  cannot run on a remote node, and one RPC per sample is what keeps the
  sampler's own footprint small.

  `held` is what the pipelines keep in memory for their body steps: the
  held-bytes budget's bytes and claims, one ETS read. Their spool files on
  disk take a directory scan, too slow for every sample, so `spool/0` is a
  call of its own, made once before a run and once after it settles. After
  a run settles both must be back where they started; anything left is a
  leak.

  Latency and throughput say whether the proxy is fast. They say nothing about
  whether it is *bounded*: a fast upstream feeding a slow client completes
  correctly whether the proxy held 64 KiB or 600 MiB to do it. Backpressure is
  judged on memory and mailbox depth, so that is what this measures.

  It also reports the node's cumulative CPU counters, so a caller that takes
  two snapshots can divide the difference by the requests served in between.
  On a machine the load generator shares, throughput moves 10 to 15% from run
  to run for reasons that have nothing to do with the proxy; the work the
  proxy itself did per request does not, which makes it the figure that can
  show a single-digit improvement.

  Reductions count only the BEAM's own work. `cpu.outside` is the node's
  running total of pipeline step work that ran outside it (WebAssembly
  guests, plugin hosts: `Pipelines.OutsideWork`), so a run whose reductions
  per request leave such work out can say so. The CPU time the node's
  child processes of the operating system spent (a WebAssembly port
  runtime, a plugin host) takes a scan of them, so `outside_cpu/0` is a call
  of its own, like `spool/0`, made at the baseline, at the end of the run
  and after it settles.

  Everything here is a plain read. The process scan is one `Process.info/2`
  per live process, a few milliseconds at ten thousand processes, which is why
  the sampler's default interval is 250 ms rather than a tick.
  """

  alias AlterneraProxy.Pipelines.OutsideWork
  alias AlterneraProxy.Proxy.ConnectionTracker
  alias AlterneraProxy.Proxy.RecordingTasks
  alias AlterneraProxy.Telemetry.RecordingBufferDepth
  alias AlterneraProxy.Testing.ChildProcessCpu
  alias AlterneraProxy.Testing.PipelineProbe

  @default_top_n 5

  @type process_entry :: %{pid: String.t(), name: String.t(), value: non_neg_integer()}

  @type snapshot :: %{
          at_ms: integer(),
          memory: %{
            total: non_neg_integer(),
            processes: non_neg_integer(),
            binary: non_neg_integer(),
            ets: non_neg_integer()
          },
          process_count: non_neg_integer(),
          run_queue: non_neg_integer(),
          connections: non_neg_integer(),
          buffers: %{optional(atom()) => %{queued: non_neg_integer(), mailbox: non_neg_integer()}},
          recording_tasks: non_neg_integer(),
          max_mailbox: non_neg_integer(),
          top_mailboxes: [process_entry()],
          max_process_memory: non_neg_integer(),
          top_memory: [process_entry()],
          held: %{
            limit_bytes: non_neg_integer(),
            held_bytes: non_neg_integer(),
            claims: non_neg_integer()
          },
          cpu: %{
            reductions: non_neg_integer(),
            runtime_ms: non_neg_integer(),
            schedulers: [{pos_integer(), non_neg_integer(), non_neg_integer()}] | nil,
            outside: %{steps: non_neg_integer(), us: non_neg_integer()}
          }
        }

  @doc """
  Take one snapshot. `top_n` bounds how many processes are named in each of
  the two rankings; the maxima are always exact.

  Every value is a plain term (pids are rendered to strings) so the result
  crosses the distribution boundary without dragging node-local references
  into the caller.
  """
  @spec snapshot(pos_integer()) :: snapshot()
  def snapshot(top_n \\ @default_top_n) when is_integer(top_n) and top_n > 0 do
    scanned = scan_processes()

    top_mailboxes = top(scanned, :mailbox, top_n)
    top_memory = top(scanned, :memory, top_n)

    %{
      at_ms: System.monotonic_time(:millisecond),
      memory: %{
        total: :erlang.memory(:total),
        processes: :erlang.memory(:processes),
        binary: :erlang.memory(:binary),
        ets: :erlang.memory(:ets)
      },
      process_count: :erlang.system_info(:process_count),
      run_queue: :erlang.statistics(:total_run_queue_lengths_all),
      connections: ConnectionTracker.count(),
      buffers: RecordingBufferDepth.sample(),
      # Unlinked recording writers running right now (pipeline executions,
      # connection rows, the buffer fallbacks): the direct write path's depth.
      recording_tasks: RecordingTasks.in_flight(),
      max_mailbox: max_value(top_mailboxes),
      top_mailboxes: top_mailboxes,
      max_process_memory: max_value(top_memory),
      top_memory: top_memory,
      held: PipelineProbe.held_bytes(),
      cpu: cpu_counters()
    }
  end

  @doc """
  Count and size of the pipelines' spool files on disk, every tenant. A
  directory scan, so it is not part of `snapshot/1`: take it before a run
  and after it settles.
  """
  @spec spool() :: %{files: non_neg_integer(), bytes: non_neg_integer()}
  def spool, do: PipelineProbe.spool_summary(:all)

  @doc """
  CPU time the node's child processes of the operating system have spent
  (`Testing.ChildProcessCpu`): `%{cpu_ms, processes}`, or nil where it
  cannot be read. A process scan, so not part of `snapshot/1`.
  """
  @spec outside_cpu() :: %{cpu_ms: float(), processes: non_neg_integer()} | nil
  def outside_cpu, do: ChildProcessCpu.read()

  # Cumulative since the VM started; only differences mean anything.
  #
  #   * `reductions` — the VM's own unit of work, independent of the clock and
  #     of what else the machine is doing. The steadiest of the three.
  #   * `schedulers` — `{id, active, total}` per normal and dirty-CPU scheduler.
  #     `active / total` over an interval is that scheduler's utilisation; a
  #     scheduler spinning while it looks for work is NOT active, so this is
  #     work done, not cores occupied. The unit is unspecified, only the ratio
  #     is usable. `nil` until `:scheduler_wall_time` is switched on, which
  #     `PerformanceMetrics` does at boot.
  #   * `runtime_ms` — OS CPU time of every VM thread, spinning included. A
  #     cross-check on the other two, and the one that is in real milliseconds.
  #   * `outside` — the pipeline steps that ran work outside the BEAM and its
  #     wall-clock µs (`Pipelines.OutsideWork`): what `reductions` leaves out.
  defp cpu_counters do
    {reductions, _since_last} = :erlang.statistics(:reductions)
    {runtime_ms, _since_last} = :erlang.statistics(:runtime)

    %{
      reductions: reductions,
      runtime_ms: runtime_ms,
      schedulers: scheduler_counters(),
      outside: OutsideWork.totals()
    }
  end

  # Normal schedulers are ids 1..S and dirty-CPU schedulers follow them. The
  # dirty-IO schedulers after those are left out: they sit idle here and would
  # only dilute the utilisation.
  defp scheduler_counters do
    case :erlang.statistics(:scheduler_wall_time_all) do
      :undefined ->
        nil

      times ->
        last_cpu_id =
          :erlang.system_info(:schedulers) + :erlang.system_info(:dirty_cpu_schedulers)

        times |> Enum.filter(fn {id, _active, _total} -> id <= last_cpu_id end) |> Enum.sort()
    end
  end

  # The process table is walked with `:erlang.processes_iterator/0`, not
  # listed with `Process.list/0`: the list is one consistent snapshot, and
  # to take it the VM locks the process table against every spawn and every
  # exit. A node under load starts and ends several processes per exchange,
  # so with a sample every 250 ms its schedulers spent about a fifth of
  # their busy time spinning on that lock (a native sample of a load run:
  # `erts_ptab_delete_element` and `erts_ptab_new_element` waiting on
  # `ptab_list_bif_engine`), and the run measured the probe. The iterator
  # takes no such lock; it may miss a process that starts during the walk,
  # which a ranking of the deepest mailboxes and largest heaps can afford.
  #
  # A process can exit between the walk and the info call; that is a `nil`,
  # not an error, and it is dropped.
  defp scan_processes, do: scan_processes(:erlang.processes_iterator(), [])

  defp scan_processes(iterator, scanned) do
    case :erlang.processes_next(iterator) do
      {pid, iterator} ->
        case Process.info(pid, [:message_queue_len, :memory]) do
          nil ->
            scan_processes(iterator, scanned)

          info ->
            scan_processes(iterator, [
              {pid, info[:message_queue_len], info[:memory]} | scanned
            ])
        end

      :none ->
        scanned
    end
  end

  defp top(scanned, :mailbox, top_n) do
    scanned
    |> Enum.filter(fn {_pid, mailbox, _memory} -> mailbox > 0 end)
    |> Enum.sort_by(fn {_pid, mailbox, _memory} -> mailbox end, :desc)
    |> Enum.take(top_n)
    |> Enum.map(fn {pid, mailbox, _memory} -> entry(pid, mailbox) end)
  end

  defp top(scanned, :memory, top_n) do
    scanned
    |> Enum.sort_by(fn {_pid, _mailbox, memory} -> memory end, :desc)
    |> Enum.take(top_n)
    |> Enum.map(fn {pid, _mailbox, memory} -> entry(pid, memory) end)
  end

  defp entry(pid, value), do: %{pid: inspect(pid), name: process_name(pid), value: value}

  defp max_value([]), do: 0
  defp max_value([%{value: value} | _]), do: value

  # Names only the handful of processes that made a ranking, so the per-sample
  # cost stays in the scan. A registered name says the most. Failing that, an
  # OTP process carries its real initial call in the dictionary. A connection
  # handler has neither — the accept worker starts it with a bare `spawn`, so
  # its initial call is `:erlang.apply/2` — and is named by the innermost
  # frame of this application on its stack, which is the codec it is running.
  defp process_name(pid) do
    case Process.info(pid, [:registered_name, :dictionary, :current_stacktrace]) do
      nil ->
        "exited"

      info ->
        case info[:registered_name] do
          name when is_atom(name) -> inspect(name)
          _ -> otp_initial_call(info) || app_frame(info) || "unnamed"
        end
    end
  end

  defp otp_initial_call(info) do
    case Keyword.get(info[:dictionary] || [], :"$initial_call") do
      {module, function, arity} -> Exception.format_mfa(module, function, arity)
      _ -> nil
    end
  end

  defp app_frame(info) do
    Enum.find_value(info[:current_stacktrace] || [], fn {module, function, arity, _location} ->
      if String.starts_with?(Atom.to_string(module), "Elixir.AlterneraProxy") do
        arity = if is_list(arity), do: length(arity), else: arity
        Exception.format_mfa(module, function, arity)
      end
    end)
  end
end
