defmodule ReactiveProxy.Testing.LoadTestProbe do
  @moduledoc """
  One read-only snapshot of what a load test needs to see *inside* the proxy
  node: memory by allocator class, the deepest mailboxes, the largest process
  heaps, the recording buffers and the live connection count.

  Called over RPC by `load_test/support/proxy_sampler.exs`, once per sampling
  interval, for the length of a scenario's proxy phase. It lives in `lib/`
  rather than in the load test because a closure defined in an `.exs` script
  cannot run on a remote node, and one RPC per sample is what keeps the
  sampler's own footprint small.

  Latency and throughput say whether the proxy is fast. They say nothing about
  whether it is *bounded*: a fast upstream feeding a slow client completes
  correctly whether the proxy held 64 KiB or 600 MiB to do it. Backpressure is
  judged on memory and mailbox depth, so that is what this measures.

  Everything here is a plain read. The process scan is one `Process.info/2`
  per live process, a few milliseconds at ten thousand processes, which is why
  the sampler's default interval is 250 ms rather than a tick.
  """

  alias ReactiveProxy.Proxy.ConnectionTracker
  alias ReactiveProxy.Telemetry.RecordingBufferDepth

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
          max_mailbox: non_neg_integer(),
          top_mailboxes: [process_entry()],
          max_process_memory: non_neg_integer(),
          top_memory: [process_entry()]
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
      max_mailbox: max_value(top_mailboxes),
      top_mailboxes: top_mailboxes,
      max_process_memory: max_value(top_memory),
      top_memory: top_memory
    }
  end

  # A process can exit between `Process.list/0` and the info call; that is a
  # `nil`, not an error, and it is dropped.
  defp scan_processes do
    for pid <- Process.list(),
        info = Process.info(pid, [:message_queue_len, :memory]),
        info != nil do
      {pid, info[:message_queue_len], info[:memory]}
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
      if String.starts_with?(Atom.to_string(module), "Elixir.ReactiveProxy") do
        arity = if is_list(arity), do: length(arity), else: arity
        Exception.format_mfa(module, function, arity)
      end
    end)
  end
end
