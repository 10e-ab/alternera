defmodule AlterneraProxy.Telemetry.InstanceHealth do
  @moduledoc """
  Point-in-time reads of the runtime's own load: scheduler utilisation,
  reductions, host load average, BEAM memory by class, and port/process
  counts against their limits.

  Every function here is a plain read with no state of its own — the caller
  (`AlterneraProxy.Telemetry.PerformanceMetrics`) folds the results into the
  minute window and keeps the state a delta needs, the previous scheduler
  and reductions readings.

  Three rules run through the whole module:

    * **A failed read is skipped, never zeroed.** `nil` means "nobody
      measured"; `0` would claim the node was idle, or that it has no RAM
      limit, which are different statements. Callers store `nil`.
    * **No reset-on-read counters.** `:cpu_sup.util/0` resets the window it
      reports on, so a 500ms sampler here would leave the health check and the
      LiveDashboard reading fragments. Scheduler wall time is a monotonic
      counter that every reader can difference independently.
    * **Cheap on the hot tick.** Everything except `socket_ports/0` is an O(1)
      BIF; the port walk is O(ports) and belongs on a slower tick.
  """

  require Logger

  alias AlterneraProxy.Proxy.MemoryPressure

  # cgroup v1 writes this (or a near neighbour) to mean "no limit". Anything
  # this large is a sentinel rather than a ceiling anyone could reach.
  # `Bitwise.bsl/2` rather than the `<<<` operator: the operator is a macro, so
  # a fully-qualified call to it reads as needing a `require` even though it
  # compiles without one. The plain function leaves nothing to check.
  @unlimited_sentinel Bitwise.bsl(1, 60)

  @socket_port_names [~c"tcp_inet", ~c"udp_inet", ~c"sctp_inet"]

  @default_cgroup_root "/sys/fs/cgroup"

  @load_warned_key {__MODULE__, :load_warned}

  @doc """
  Turns on the scheduler wall-time counters. Idempotent, and safe to call from
  any process.

  Without this `:erlang.statistics(:scheduler_wall_time_all)` returns
  `:undefined` forever, so `sample_cpu/1` can never produce a reading.
  """
  @spec enable_scheduler_wall_time() :: :ok
  def enable_scheduler_wall_time do
    _ = :erlang.system_flag(:scheduler_wall_time, true)
    :ok
  end

  @doc """
  Scheduler utilisation since `prev`, split by scheduler class.

  Returns `{sample, next_prev}`. The sample is `nil` on the first call (there
  is no baseline to difference against yet), when the counters are disabled,
  or when no wall-clock time separates the two readings — all three are
  "nothing to say", never "0 %".

  The split matters: TLS and crypto NIFs run on the dirty CPU schedulers, so a
  proxy can be saturated there while the normal schedulers look idle.
  """
  @spec sample_cpu(list() | nil, list() | nil) ::
          {%{normal: float(), dirty_cpu: float(), dirty_io: float()} | nil, list() | nil}
  def sample_cpu(prev, now \\ nil) do
    case now || read_scheduler_wall_time() do
      nil -> {nil, nil}
      current when is_nil(prev) -> {nil, current}
      current -> {utilisation(prev, current), current}
    end
  end

  @doc """
  Reductions the node ran since `prev`, the previous cumulative reading, as
  `{delta, current}` for the caller to keep. A reduction is the VM's own unit
  of work; the count has no clock in it, so a busy host does not move it.

  Only the cumulative total of `:erlang.statistics(:reductions)` is read: its
  second element counts since the last call by ANY process, a reset-on-read
  counter. With no `prev` (the first tick after a start or a reset) the delta
  is `0` and the reading only lays down the baseline.
  """
  @spec sample_reductions(non_neg_integer() | nil) :: {non_neg_integer(), non_neg_integer()}
  def sample_reductions(prev) do
    {current, _since_last_call} = :erlang.statistics(:reductions)

    case prev do
      nil -> {0, current}
      prev -> {max(current - prev, 0), current}
    end
  end

  defp read_scheduler_wall_time do
    case :erlang.statistics(:scheduler_wall_time_all) do
      :undefined -> nil
      times -> Enum.sort(times)
    end
  end

  defp utilisation(prev, current) do
    prev_by_id = Map.new(prev, fn {id, active, total} -> {id, {active, total}} end)

    deltas =
      Enum.reduce(current, %{}, fn {id, active, total}, acc ->
        {prev_active, prev_total} = Map.get(prev_by_id, id, {active, total})

        Map.update(
          acc,
          scheduler_class(id),
          {active - prev_active, total - prev_total},
          fn {a, t} -> {a + (active - prev_active), t + (total - prev_total)} end
        )
      end)

    # Every class stood still: the two readings describe the same instant, so
    # there is no utilisation to report. Reporting 0 % here would draw an idle
    # node for a window that was never observed.
    if Enum.all?(deltas, fn {_class, {_active, total}} -> total <= 0 end) do
      nil
    else
      %{
        normal: class_percent(deltas, :normal),
        dirty_cpu: class_percent(deltas, :dirty_cpu),
        dirty_io: class_percent(deltas, :dirty_io)
      }
    end
  end

  # Ids are contiguous and ordered: normal schedulers first, then dirty CPU,
  # then dirty IO.
  defp scheduler_class(id) do
    normal = :erlang.system_info(:schedulers)
    dirty_cpu = :erlang.system_info(:dirty_cpu_schedulers)

    cond do
      id <= normal -> :normal
      id <= normal + dirty_cpu -> :dirty_cpu
      true -> :dirty_io
    end
  end

  # A class whose schedulers all slept has no available time to have been busy
  # in, which is 0 % busy — not "unmeasured". Only the all-classes-still case
  # above is unmeasured.
  defp class_percent(deltas, class) do
    case Map.get(deltas, class) do
      {active, total} when total > 0 ->
        (active / total * 100) |> min(100.0) |> max(0.0) |> Float.round(1)

      _ ->
        0.0
    end
  end

  @doc """
  Host one-minute load average divided by the core count, with the core count.

  `nil` when `:os_mon` cannot answer. Warns once per VM so a misconfigured
  install says so, without a line every 500ms.
  """
  @spec sample_load() :: %{load_per_core: float(), cpu_count: pos_integer()} | nil
  def sample_load do
    cores = cpu_count()
    avg1 = :cpu_sup.avg1()

    if is_number(avg1) and cores > 0 do
      %{load_per_core: Float.round(avg1 / 256 / cores, 2), cpu_count: cores}
    end
  rescue
    e ->
      warn_load_once(Exception.message(e))
      nil
  catch
    :exit, reason ->
      warn_load_once(inspect(reason))
      nil
  end

  defp warn_load_once(detail) do
    if :persistent_term.get(@load_warned_key, false) do
      :ok
    else
      :persistent_term.put(@load_warned_key, true)

      Logger.warning(
        "[InstanceHealth] host load average unavailable (is :os_mon started?): #{detail}"
      )
    end
  end

  @doc "Logical processors available to this VM, with the same fallbacks the health check uses."
  @spec cpu_count() :: non_neg_integer()
  def cpu_count do
    case :erlang.system_info(:logical_processors_available) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        case :erlang.system_info(:logical_processors) do
          n when is_integer(n) and n > 0 -> n
          _ -> :erlang.system_info(:schedulers_online)
        end
    end
  end

  @doc """
  Runtime memory by class, in bytes.

  `binary` is the one to watch on a proxy: request and response bodies and TLS
  buffers are refc binaries, so a leak shows there first and nowhere else.
  """
  @spec sample_memory() :: %{
          total: integer(),
          processes: integer(),
          binary: integer(),
          ets: integer()
        }
  def sample_memory do
    memory = :erlang.memory()

    %{
      total: Keyword.get(memory, :total, 0),
      processes: Keyword.get(memory, :processes, 0),
      binary: Keyword.get(memory, :binary, 0),
      ets: Keyword.get(memory, :ets, 0)
    }
  end

  @doc "Port and process counts with the limits they are approaching. O(1)."
  @spec sample_counts() :: %{
          port_count: integer(),
          port_limit: integer(),
          process_count: integer(),
          process_limit: integer()
        }
  def sample_counts do
    %{
      port_count: :erlang.system_info(:port_count),
      port_limit: :erlang.system_info(:port_limit),
      process_count: :erlang.system_info(:process_count),
      process_limit: :erlang.system_info(:process_limit)
    }
  end

  @doc """
  How many open ports are sockets.

  Walks every port, so this is O(ports) and belongs on a slow tick. A port that
  closes mid-walk answers `nil` and is not counted — it is gone either way.

  Note for readers of the number: a TLS connection holds more than one port, so
  this is never a connection count.
  """
  @spec socket_ports() :: non_neg_integer()
  def socket_ports do
    Enum.count(Port.list(), fn port ->
      case Port.info(port, :name) do
        {:name, name} -> name in @socket_port_names
        nil -> false
      end
    end)
  end

  @doc """
  The memory ceiling this runtime is actually bound by, as `{bytes, source}`.

  A container limit wins when one is set, because inside a container the host's
  total RAM is not a ceiling the process can ever reach. `nil` when neither is
  known yet — `MemoryPressure` answers `{0, 0}` until its first poll, and that
  sentinel means "not measured", never "no memory".
  """
  @spec memory_ceiling(String.t()) :: {pos_integer(), :container | :host} | nil
  def memory_ceiling(root \\ @default_cgroup_root) do
    case cgroup_limit(root) do
      nil -> host_ceiling()
      bytes -> {bytes, :container}
    end
  end

  defp cgroup_limit(root) do
    read_limit(Path.join(root, "memory.max")) ||
      read_limit(Path.join(root, "memory/memory.limit_in_bytes"))
  end

  defp read_limit(path) do
    case File.read(path) do
      {:ok, contents} ->
        parse_limit(String.trim(contents))

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        Logger.warning("[InstanceHealth] could not read #{path}: #{inspect(reason)}")
        nil
    end
  end

  # "max" (v2) and a sentinel near 2^63 (v1) both mean "no limit", which is not
  # a ceiling — fall through to the host figure rather than plotting a number
  # nine exabytes tall.
  defp parse_limit("max"), do: nil

  defp parse_limit(value) do
    case Integer.parse(value) do
      {bytes, _rest} when bytes > 0 and bytes < @unlimited_sentinel -> bytes
      _ -> nil
    end
  end

  defp host_ceiling do
    case MemoryPressure.read_system_memory() do
      {_free, total} when total > 0 -> {total, :host}
      _ -> nil
    end
  end
end
