# Samples the PROXY node's memory and mailboxes while a scenario runs.
#
# Throughput and latency say whether the proxy is fast. Whether it is BOUNDED
# — whether a slow client or a slow upstream made it hold megabytes it should
# have pushed back on — only shows in the proxy's own memory, so that is read
# from the proxy over distribution, once per interval, for exactly the length
# of the measured phase.
#
# Each sample is one RPC to `Alternera.Testing.LoadTestProbe.snapshot/1`.
# When the node is unreachable, or runs a build that predates the probe, the
# sampler reports itself unavailable once and every call becomes a no-op: a
# load test never fails because it could not be observed.
#
# What the pipelines hold for their body steps is read the same way: the
# held-bytes budget rides on every snapshot (`held`), and the count of spool
# files on disk (`LoadTestProbe.spool/0`, a directory scan) is taken at the
# baseline and after the settle. A settled reading that still holds bytes,
# claims or extra spool files is a leak, which the settled ceilings turn into
# a failed run.
#
# Reductions count only the BEAM's own work. Each snapshot also carries the
# node's total of pipeline step work that ran outside it (`cpu.outside`:
# WebAssembly guests, plugin hosts), and the CPU time of the node's child
# processes of the operating system (`LoadTestProbe.outside_cpu/0`, a process
# scan) is read at the baseline, the end and after the settle, so a run whose
# reductions per request leave such work out says so and says how much.

defmodule LoadTest.ProxySampler do
  @probe Alternera.Testing.LoadTestProbe
  @rpc_timeout_ms 5_000
  @default_interval_ms 250
  @mib 1_048_576

  @doc """
  True when a snapshot can be taken. Prints the reason once when it cannot.
  """
  def available? do
    case :persistent_term.get({__MODULE__, :available}, :unknown) do
      :unknown ->
        result = probe_available?()
        :persistent_term.put({__MODULE__, :available}, result)
        result

      known ->
        known
    end
  end

  defp probe_available? do
    node = LoadTest.Common.proxy_node()

    cond do
      not Node.alive?() ->
        IO.puts("   └─ Proxy sampler off: this node has no distribution (run with --name)")
        false

      is_nil(node) or not Node.connect(node) ->
        IO.puts("   └─ Proxy sampler off: cannot reach the proxy node")
        false

      true ->
        case :rpc.call(node, @probe, :snapshot, [1], @rpc_timeout_ms) do
          %{memory: _} ->
            true

          {:badrpc, reason} ->
            IO.puts(
              "   └─ Proxy sampler off: #{inspect(@probe)} not callable on #{node} " <>
                "(#{inspect(reason, limit: 3)}) — restart the proxy on a build that has it"
            )

            false
        end
    end
  end

  @doc "The pipelines' spool files on disk (`%{files, bytes}`), or nil."
  def spool do
    if available?() do
      case :rpc.call(LoadTest.Common.proxy_node(), @probe, :spool, [], @rpc_timeout_ms) do
        %{files: _} = spool -> spool
        {:badrpc, _reason} -> nil
      end
    end
  end

  @doc "CPU the proxy node's child processes have spent (`%{cpu_ms, processes}`), or nil."
  def outside_cpu do
    if available?() do
      case :rpc.call(LoadTest.Common.proxy_node(), @probe, :outside_cpu, [], @rpc_timeout_ms) do
        %{cpu_ms: _} = cpu -> cpu
        # A proxy build that predates the call, or a host it cannot read.
        _other -> nil
      end
    end
  end

  @doc "One snapshot, or nil when the proxy cannot be sampled."
  def snapshot(top_n \\ 5) do
    if available?() do
      case :rpc.call(LoadTest.Common.proxy_node(), @probe, :snapshot, [top_n], @rpc_timeout_ms) do
        %{memory: _} = snapshot -> snapshot
        {:badrpc, _reason} -> nil
      end
    end
  end

  @doc """
  Run `fun` while sampling the proxy. Returns `{fun_result, summary | nil}`.

  The baseline is taken before `fun` starts, so every peak is also reported as
  growth over it: an absolute figure depends on what the node was already
  holding, growth does not.
  """
  def measure(fun, opts \\ []) when is_function(fun, 0) do
    if Keyword.get(opts, :enabled, true) and available?() do
      interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
      baseline = snapshot()
      baseline_spool = spool()
      baseline_outside_cpu = outside_cpu()
      sampler = start(interval_ms)

      try do
        result = fun.()
        summary = summarize(baseline, stop(sampler))

        summary =
          summary &&
            summary
            |> put_if(:baseline_spool_files, baseline_spool && baseline_spool.files)
            |> put_if(
              :baseline_outside_cpu_ms,
              baseline_outside_cpu && baseline_outside_cpu.cpu_ms
            )
            |> put_if(:outside_cpu_ms, outside_cpu_since(baseline_outside_cpu))

        {result, summary}
      rescue
        error ->
          stop(sampler)
          reraise error, __STACKTRACE__
      end
    else
      {fun.(), nil}
    end
  end

  @doc """
  Add the post-cleanup reading to a summary. Growth that is still there after
  the sockets have closed is not a peak, it is retention.
  """
  def settle(nil), do: nil

  def settle(summary) do
    case snapshot() do
      nil ->
        summary

      settled ->
        summary
        |> Map.merge(settled_held(settled, summary))
        |> Map.merge(%{
          settled_total_mb: mb(settled.memory.total),
          settled_growth_mb: mb(settled.memory.total - summary.baseline_total_bytes),
          settled_max_mailbox: settled.max_mailbox,
          # The post-cleanup reading is taken after a FIXED wait, not when the
          # proxy is idle. Rows still queued here are recording work the
          # `_settled` CPU figures have not been charged for yet, so the
          # "including clean-up" cost is a lower bound whenever this is not 0.
          settled_buffer_queued: Map.new(settled.buffers, fn {label, b} -> {label, b.queued} end)
        })
        |> Map.merge(
          cpu_between(
            %{cpu: summary[:baseline_cpu], at_ms: summary[:baseline_at_ms]},
            settled,
            "_settled"
          )
        )
        |> put_if(
          :outside_cpu_ms_settled,
          summary[:baseline_outside_cpu_ms] &&
            outside_cpu_since(%{cpu_ms: summary[:baseline_outside_cpu_ms]})
        )
    end
  end

  # The child processes' CPU since `baseline`, in ms; nil when either
  # reading is missing. Never negative: a process that exited took its time
  # with it.
  defp outside_cpu_since(nil), do: nil

  defp outside_cpu_since(%{cpu_ms: before}) do
    case outside_cpu() do
      %{cpu_ms: now} -> Float.round(max(now - before, 0.0), 1)
      nil -> nil
    end
  end

  # What the pipelines still hold once the run is over: the budget's bytes
  # and claims, and the spool files beyond the baseline's.
  defp settled_held(settled, summary) do
    held = Map.get(settled, :held) || %{}

    files_left =
      case {spool(), summary[:baseline_spool_files]} do
        {%{files: now}, before} when is_integer(before) -> max(now - before, 0)
        {%{files: now}, nil} -> now
        _ -> nil
      end

    %{
      settled_held_bytes: Map.get(held, :held_bytes),
      settled_held_claims: Map.get(held, :claims),
      settled_spool_files_left: files_left
    }
  end

  defp start(interval_ms) do
    parent = self()
    spawn_link(fn -> loop(parent, interval_ms, []) end)
  end

  defp stop(sampler) do
    ref = Process.monitor(sampler)
    send(sampler, {:stop, self()})

    receive do
      {:samples, ^sampler, samples} ->
        Process.demonitor(ref, [:flush])
        samples

      {:DOWN, ^ref, :process, ^sampler, _reason} ->
        []
    after
      @rpc_timeout_ms * 2 -> []
    end
  end

  defp loop(parent, interval_ms, samples) do
    receive do
      {:stop, ^parent} ->
        # One last reading: a short scenario can finish inside one interval.
        send(parent, {:samples, self(), Enum.reverse(add_sample(samples))})
    after
      interval_ms -> loop(parent, interval_ms, add_sample(samples))
    end
  end

  defp add_sample(samples) do
    case snapshot() do
      nil -> samples
      sample -> [sample | samples]
    end
  end

  @doc false
  def summarize(nil, _samples), do: nil
  def summarize(_baseline, []), do: nil

  def summarize(baseline, samples) do
    peak_total = peak(samples, & &1.memory.total)
    peak_binary = peak(samples, & &1.memory.binary)
    peak_processes = peak(samples, & &1.memory.processes)
    peak_ets = peak(samples, & &1.memory.ets)

    deepest =
      samples |> Enum.flat_map(& &1.top_mailboxes) |> Enum.max_by(& &1.value, fn -> nil end)

    heaviest = samples |> Enum.flat_map(& &1.top_memory) |> Enum.max_by(& &1.value, fn -> nil end)

    %{
      samples: length(samples),
      baseline_total_bytes: baseline.memory.total,
      baseline_total_mb: mb(baseline.memory.total),
      peak_total_mb: mb(peak_total),
      peak_growth_mb: mb(peak_total - baseline.memory.total),
      peak_binary_mb: mb(peak_binary),
      peak_binary_growth_mb: mb(peak_binary - baseline.memory.binary),
      peak_processes_mb: mb(peak_processes),
      peak_ets_mb: mb(peak_ets),
      peak_process_count: peak(samples, & &1.process_count),
      peak_connections: peak(samples, & &1.connections),
      peak_run_queue: peak(samples, & &1.run_queue),
      max_mailbox: peak(samples, & &1.max_mailbox),
      max_mailbox_process: deepest && deepest.name,
      max_process_memory_mb: mb(peak(samples, & &1.max_process_memory)),
      max_process_memory_process: heaviest && heaviest.name,
      peak_buffer_queued: peak_buffers(samples, :queued),
      peak_buffer_mailbox: peak_buffers(samples, :mailbox),
      # A probe without the key (an older proxy build) reads as 0.
      peak_recording_tasks: peak(samples, &Map.get(&1, :recording_tasks, 0)),
      peak_held_bytes: peak(samples, &held(&1, :held_bytes)),
      peak_held_claims: peak(samples, &held(&1, :claims))
    }
    |> Map.merge(cpu_between(baseline, List.last(samples), ""))
    |> Map.put(:baseline_cpu, Map.get(baseline, :cpu))
    |> Map.put(:baseline_at_ms, baseline.at_ms)
  end

  # CPU the proxy node spent between two snapshots.
  #
  #   core_ms      scheduler time actually spent working, in core-milliseconds:
  #                each scheduler's utilisation over the interval, summed, times
  #                the interval. A scheduler spinning for work is not counted.
  #   cores_busy   the same, as an average number of busy cores.
  #   runtime_ms   OS CPU time of every VM thread, spinning included.
  #   reductions   the VM's own unit of work; no clock involved.
  #   outside      pipeline steps that ran work outside the BEAM, and its
  #                wall-clock µs, which `reductions` leaves out; absent
  #                against a probe that predates the counter.
  #
  # Empty against a proxy whose probe predates the counters.
  defp cpu_between(%{cpu: %{} = from, at_ms: t0}, %{cpu: %{} = to, at_ms: t1}, suffix)
       when t1 > t0 do
    wall_ms = t1 - t0
    cores_busy = cores_busy(from.schedulers, to.schedulers)

    %{
      "cpu_wall_ms#{suffix}": wall_ms,
      "cpu_reductions#{suffix}": to.reductions - from.reductions,
      "cpu_runtime_ms#{suffix}": to.runtime_ms - from.runtime_ms,
      "cpu_cores_busy#{suffix}": cores_busy && Float.round(cores_busy, 2),
      "cpu_core_ms#{suffix}": cores_busy && Float.round(cores_busy * wall_ms, 1)
    }
    |> Map.merge(outside_between(Map.get(from, :outside), Map.get(to, :outside), suffix))
  end

  defp outside_between(%{steps: s0, us: us0}, %{steps: s1, us: us1}, suffix),
    do: %{"cpu_outside_steps#{suffix}": s1 - s0, "cpu_outside_us#{suffix}": us1 - us0}

  defp outside_between(_from, _to, _suffix), do: %{}

  defp cpu_between(_from, _to, _suffix), do: %{}

  defp cores_busy(nil, _to), do: nil
  defp cores_busy(_from, nil), do: nil

  defp cores_busy(from, to) do
    from = Map.new(from, fn {id, active, total} -> {id, {active, total}} end)

    Enum.reduce(to, 0.0, fn {id, active, total}, acc ->
      case Map.get(from, id) do
        {active0, total0} when total > total0 -> acc + (active - active0) / (total - total0)
        _ -> acc
      end
    end)
  end

  @doc """
  Divide the phase's CPU by the requests it served. The headline figure is
  `cpu_us_per_request`, core-microseconds of scheduler work per request.

  The `_settled` variants run from the same baseline to the post-cleanup
  snapshot, so they include work the proxy deferred past the end of the
  traffic, which for a recording proxy is the buffer flush. Idle time adds
  nothing to them: only active scheduler time and reductions are counted.
  """
  def per_request(nil, _requests), do: nil
  def per_request(summary, requests) when not is_number(requests) or requests <= 0, do: summary

  def per_request(summary, requests) do
    Enum.reduce(["", "_settled"], summary, fn suffix, acc ->
      core_ms = Map.get(acc, :"cpu_core_ms#{suffix}")
      runtime_ms = Map.get(acc, :"cpu_runtime_ms#{suffix}")
      reductions = Map.get(acc, :"cpu_reductions#{suffix}")
      outside_us = Map.get(acc, :"cpu_outside_us#{suffix}")
      outside_steps = Map.get(acc, :"cpu_outside_steps#{suffix}")
      outside_cpu_ms = Map.get(acc, :"outside_cpu_ms#{suffix}")

      acc
      |> put_if(
        :"cpu_us_per_request#{suffix}",
        core_ms && Float.round(core_ms * 1000 / requests, 1)
      )
      |> put_if(
        :"cpu_runtime_us_per_request#{suffix}",
        runtime_ms && Float.round(runtime_ms * 1000 / requests, 1)
      )
      |> put_if(
        :"cpu_reductions_per_request#{suffix}",
        reductions && round(reductions / requests)
      )
      # Work the reductions leave out: the steps' wall-clock time outside
      # the BEAM, how many steps ran some, and the child processes' CPU.
      |> put_if(
        :"cpu_outside_us_per_request#{suffix}",
        outside_us && Float.round(outside_us / requests, 1)
      )
      |> put_if(
        :"cpu_outside_steps_per_request#{suffix}",
        outside_steps && Float.round(outside_steps / requests, 3)
      )
      |> put_if(
        :"outside_cpu_us_per_request#{suffix}",
        outside_cpu_ms && Float.round(outside_cpu_ms * 1000 / requests, 1)
      )
    end)
    |> Map.put(:cpu_requests, requests)
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  @doc """
  Mean, standard deviation and CV of the per-request CPU figures across
  replicates: `%{field => %{mean:, stddev:, cv_pct:, ...}}`. `worst/1` keeps
  the maximum, which is right for a ceiling and wrong for a comparison.
  """
  def cpu_spread(summaries) do
    present = Enum.reject(summaries, &is_nil/1)

    for field <- [
          :cpu_us_per_request,
          :cpu_reductions_per_request,
          :cpu_runtime_us_per_request,
          :cpu_us_per_request_settled,
          :cpu_reductions_per_request_settled,
          :cpu_cores_busy
        ],
        values = present |> Enum.map(&Map.get(&1, field)) |> Enum.filter(&is_number/1),
        values != [],
        into: %{} do
      {field, LoadTest.Replicates.describe(values)}
    end
  end

  defp peak(samples, fun), do: samples |> Enum.map(fun) |> Enum.max()

  # A probe that predates the held-bytes field reads as nothing held.
  defp held(sample, key), do: get_in(sample, [Access.key(:held, %{}), key]) || 0

  defp peak_buffers(samples, field) do
    Enum.reduce(samples, %{}, fn sample, acc ->
      Enum.reduce(sample.buffers, acc, fn {label, reading}, acc ->
        Map.update(acc, label, reading[field], &max(&1, reading[field]))
      end)
    end)
  end

  defp mb(bytes), do: Float.round(bytes / @mib, 1)

  @doc """
  The worst reading of each field across several summaries (one per
  replicate). A ceiling is about the worst run, not the average one.
  """
  def worst([]), do: nil

  def worst(summaries) do
    case Enum.reject(summaries, &is_nil/1) do
      [] ->
        nil

      present ->
        # The two name keys are excluded here rather than given a `worst_of/2`
        # clause of their own: `Map.put/3` below settles both unconditionally,
        # so anything computed for them was discarded.
        keys =
          present
          |> Enum.flat_map(&Map.keys/1)
          |> Enum.uniq()
          |> Enum.reject(&(&1 in [:max_mailbox_process, :max_process_memory_process]))

        keys
        |> Map.new(fn key -> {key, worst_of(key, Enum.map(present, &Map.get(&1, key)))} end)
        # A process name belongs to the maximum it names, so it comes from the
        # replicate that holds that maximum, not from a "max" of two strings.
        |> Map.put(:max_mailbox_process, name_at_max(present, :max_mailbox, :max_mailbox_process))
        |> Map.put(
          :max_process_memory_process,
          name_at_max(present, :max_process_memory_mb, :max_process_memory_process)
        )
    end
  end

  defp name_at_max(summaries, value_key, name_key) do
    summaries |> Enum.max_by(&Map.get(&1, value_key)) |> Map.get(name_key)
  end

  defp worst_of(key, values)
       when key in [:peak_buffer_queued, :peak_buffer_mailbox, :settled_buffer_queued] do
    Enum.reduce(values, %{}, fn map, acc ->
      Map.merge(acc, map || %{}, fn _k, a, b -> max(a, b) end)
    end)
  end

  defp worst_of(key, _values) when key in [:baseline_cpu, :baseline_at_ms], do: nil

  defp worst_of(_key, values) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      present -> Enum.max(present)
    end
  end

  defp print_settled(%{settled_growth_mb: _} = s) do
    IO.puts(
      "     after cleanup    #{s.settled_total_mb} MB total (#{signed(s.settled_growth_mb)} vs baseline), " <>
        "deepest mailbox #{s.settled_max_mailbox}"
    )

    case s[:settled_buffer_queued] |> Kernel.||(%{}) |> Enum.filter(fn {_l, n} -> n > 0 end) do
      [] ->
        :ok

      still_queued ->
        IO.puts(
          "     ⚠ still queued    " <>
            Enum.map_join(still_queued, ", ", fn {label, n} -> "#{label} #{n} rows" end) <>
            " — the proxy had not finished recording when this was read, so the" <>
            " figures incl. deferred work are a lower bound"
        )
    end
  end

  defp print_settled(_s), do: :ok

  defp print_held(s) do
    if Map.get(s, :peak_held_bytes, 0) > 0 or Map.has_key?(s, :settled_held_bytes) do
      IO.puts(
        "     held bodies      peak #{mb(s.peak_held_bytes)} MB in #{s.peak_held_claims} claims; " <>
          "after cleanup #{s[:settled_held_bytes] || "?"} bytes, #{s[:settled_held_claims] || "?"} claims, " <>
          "#{s[:settled_spool_files_left] || "?"} spool files left"
      )
    end
  end

  @doc "Print a summary under a scenario's result table."
  def print(nil), do: :ok

  def print(s) do
    IO.puts("   Proxy node (#{s.samples} samples, baseline #{s.baseline_total_mb} MB)")

    IO.puts(
      "     memory peak      #{s.peak_total_mb} MB total (#{signed(s.peak_growth_mb)}), " <>
        "binary #{s.peak_binary_mb} MB (#{signed(s.peak_binary_growth_mb)}), " <>
        "processes #{s.peak_processes_mb} MB, ets #{s.peak_ets_mb} MB"
    )

    print_settled(s)

    IO.puts(
      "     deepest mailbox  #{s.max_mailbox}#{named(s.max_mailbox_process, s.max_mailbox)}"
    )

    IO.puts(
      "     largest process  #{s.max_process_memory_mb} MB#{named(s.max_process_memory_process, 1)}"
    )

    IO.puts(
      "     peaks            #{s.peak_connections} connections, #{s.peak_process_count} processes, " <>
        "run queue #{s.peak_run_queue}"
    )

    print_held(s)
    print_cpu(s)

    queued = s.peak_buffer_queued |> Enum.filter(fn {_label, n} -> n > 0 end)

    if queued != [] do
      IO.puts(
        "     recording queue  " <>
          Enum.map_join(queued, ", ", fn {label, n} -> "#{label} #{n} rows" end)
      )
    end

    if (s[:peak_recording_tasks] || 0) > 0 do
      IO.puts("     recording tasks  peak #{s.peak_recording_tasks} in flight")
    end
  end

  defp print_cpu(%{cpu_us_per_request: us} = s) do
    spread = Map.get(s, :cpu_spread, %{})

    IO.puts(
      "     CPU per request  #{with_spread(us, spread[:cpu_us_per_request])} µs of scheduler work, " <>
        "#{with_spread(s.cpu_reductions_per_request, spread[:cpu_reductions_per_request])} reductions" <>
        "  (#{s[:cpu_cores_busy]} cores busy, #{s.cpu_requests} requests)"
    )

    if (s[:cpu_outside_us_per_request] || 0) > 0 do
      IO.puts(
        "       ! not counted #{fmt(s.cpu_outside_us_per_request)} µs per request ran outside the BEAM " <>
          "(#{fmt(s[:cpu_outside_steps_per_request])} steps per request: WebAssembly, plugin hosts)" <>
          if(s[:outside_cpu_us_per_request],
            do: ", child processes' CPU #{fmt(s.outside_cpu_us_per_request)} µs per request",
            else: ""
          )
      )
    end

    if settled = s[:cpu_us_per_request_settled] do
      IO.puts(
        "       incl. deferred #{with_spread(settled, spread[:cpu_us_per_request_settled])} µs, " <>
          "#{with_spread(s[:cpu_reductions_per_request_settled], spread[:cpu_reductions_per_request_settled])} reductions" <>
          "  (through socket cleanup: recording flush and other work the proxy put off)"
      )
    end
  end

  defp print_cpu(_summary), do: :ok

  # With replicates the headline is the mean, and the spread says how far a
  # difference between two builds has to go before it means anything.
  defp with_spread(_value, %{n: n, mean: mean, stddev: stddev, cv_pct: cv}) when n > 1,
    do: "#{fmt(mean)} ± #{fmt(stddev)} (CV #{cv}%)"

  defp with_spread(value, _spread), do: fmt(value)

  # See LoadTest.Format (support/format.exs) — shared with replicates.exs.
  defp fmt(value), do: LoadTest.Format.num(value)

  defp named(nil, _value), do: ""
  defp named(_name, 0), do: ""
  defp named(name, _value), do: "  (#{name})"

  defp signed(value), do: LoadTest.Format.signed(value)

  @doc """
  Check a summary against ceilings. Returns a list of violation strings, empty
  when every set ceiling holds. A nil ceiling is not checked; a nil summary
  violates any set ceiling, because a bound nobody measured was not met.
  """
  def violations(summary, ceilings) do
    set = Enum.reject(ceilings, fn {_key, limit} -> is_nil(limit) end)

    cond do
      set == [] ->
        []

      is_nil(summary) ->
        ["ceilings were set but the proxy node could not be sampled"]

      true ->
        Enum.flat_map(set, fn
          {:max_mem_growth_mb, limit} ->
            over(summary.peak_growth_mb, limit, "peak memory growth", "MB", nil)

          {:max_binary_growth_mb, limit} ->
            over(summary.peak_binary_growth_mb, limit, "peak binary memory growth", "MB", nil)

          {:max_mailbox, limit} ->
            over(
              summary.max_mailbox,
              limit,
              "deepest mailbox",
              "messages",
              summary.max_mailbox_process
            )

          {:max_held_bytes_settled, limit} ->
            settled_over(summary[:settled_held_bytes], limit, "held bytes after cleanup", "bytes")

          {:max_spool_files_settled, limit} ->
            settled_over(
              summary[:settled_spool_files_left],
              limit,
              "spool files left after cleanup",
              "files"
            )

          {:max_process_mb, limit} ->
            over(
              summary.max_process_memory_mb,
              limit,
              "largest process",
              "MB",
              summary.max_process_memory_process
            )
        end)
    end
  end

  # A settled ceiling with no settled reading was not met.
  defp settled_over(nil, limit, label, unit),
    do: ["#{label} could not be read (ceiling #{limit} #{unit})"]

  defp settled_over(value, limit, label, unit), do: over(value, limit, label, unit, nil)

  defp over(value, limit, label, unit, process) when value > limit do
    who = if process, do: " (#{process})", else: ""
    ["#{label} #{value} #{unit}#{who} exceeds the ceiling of #{limit} #{unit}"]
  end

  defp over(_value, _limit, _label, _unit, _process), do: []
end
