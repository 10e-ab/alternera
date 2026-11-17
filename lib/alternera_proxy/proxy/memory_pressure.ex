defmodule AlterneraProxy.Proxy.MemoryPressure do
  @moduledoc """
  Monitors system RAM and writes an adaptive H2 inbound window size to `:persistent_term`.

  Polls `:memsup` every 5 seconds, maps available RAM (bytes) to a window tier, and writes
  the result at `{AlterneraProxy.Proxy.MemoryPressure, :window_bytes}`. Only writes and logs
  when the tier changes to avoid global GC churn from `:persistent_term.put`.

  ## Tiers

  | Available RAM | Window bytes | ~Max RAM per connection |
  |---------------|-------------|------------------------|
  | ≥ 6 GB        | 4 MB        | ~8 MB                  |
  | ≥ 4 GB        | 2 MB        | ~4 MB                  |
  | ≥ 1 GB        | 512 KB      | ~1 MB                  |
  | ≥ 256 MB      | 128 KB      | ~256 KB                |
  | < 256 MB      | 65 535 (H2 default) | ~128 KB      |

  ## The held-bytes budget

  On the same tick it compares the VM's own memory (`:erlang.memory(:total)`)
  with the memory the instance may use: the container's cgroup limit when
  one can be read (`memory.max`, cgroup v2, or `memory.limit_in_bytes`,
  v1), else the system's total. As the VM nears it the share of the
  held-bytes budget's limit in force falls (`HeldBytesBudget.scale_limit/2`),
  so steps and codecs are refused room before the VM runs out of it:

  | VM's share of the memory | Budget limit in force |
  |--------------------------|-----------------------|
  | < 70 %                   | 100 %                 |
  | ≥ 70 %                   | 50 %                  |
  | ≥ 80 %                   | 25 %                  |
  | ≥ 90 %                   | 10 %                  |

  Like the window it changes only when the tier does, and it logs each
  change. The VM's own memory is what the budget can act on, so it is the
  measure: a cgroup also counts page cache and anything else in the
  container, which the share does not see, so under that pressure the
  budget is lowered later rather than sooner, never for memory the VM
  does not hold. The cgroup's limit is read once, at start. A lower share
  comes in at once; a share is given back only once
  the VM's share is 5 points below the tier's threshold, so a VM hovering
  at one does not flip the limit on every poll. `pool_internals: [memory_pressure_budget: false]` leaves the
  budget alone (the test config does, so a test's limit is its own).
  """

  use GenServer
  require Logger

  import Bitwise

  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Settings.Defaults

  defp poll_interval_ms,
    do: Defaults.pool_internal(:memory_pressure_poll_ms, 5_000)

  @term_key {__MODULE__, :window_bytes}
  @memory_term_key {__MODULE__, :system_memory}

  # Sentinel for the lowest tier — the RFC 7540 default window size.
  # Threshold is 0 so it correctly acts as the catch-all fallback for any free
  # RAM amount below the first @tiers entry. Using 256MB here would make the
  # log misleadingly say "≥256 MB threshold" even when free RAM is e.g. 100 MB.
  @default_tier {0, 65_535}

  # Window size tiers (available bytes threshold → window bytes), highest first.
  # @default_tier covers the < 256 MB case and is NOT in this list.
  @tiers [
    {6 * 1024 * 1024 * 1024, 4_194_304},
    {4 * 1024 * 1024 * 1024, 2_097_152},
    {1 * 1024 * 1024 * 1024, 524_288},
    {256 * 1024 * 1024, 131_072}
  ]

  # The VM's share of the memory it may use (percent) → the share of the
  # held-bytes budget's limit in force (percent), highest first.
  @budget_tiers [{90, 10}, {80, 25}, {70, 50}]

  # How far below a tier's threshold the VM's share must fall before the
  # budget's share is raised again (`budget_scale/2`).
  @hysteresis_percent 5

  @cgroup_limit_files ["/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory/memory.limit_in_bytes"]

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc "Returns the `:persistent_term` key used for the adaptive window size."
  def term_key, do: @term_key

  @doc """
  Returns the last-polled `{free_bytes, total_bytes}` from `:persistent_term`.
  Defaults to `{0, 0}` before the first poll completes.
  """
  def read_system_memory do
    :persistent_term.get(@memory_term_key, {0, 0})
  end

  defp read_free_bytes do
    data = :memsup.get_system_memory_data()
    total = Keyword.get(data, :total_memory, 0)

    free =
      case Keyword.fetch(data, :available_memory) do
        {:ok, val} ->
          val

        :error ->
          Keyword.get(data, :free_memory, 0) +
            Keyword.get(data, :cached_memory, 0) +
            Keyword.get(data, :buffered_memory, 0)
      end

    {free, total}
  rescue
    e ->
      Logger.warning(
        "[MemoryPressure] read_free_bytes failed (is :os_mon started?): #{inspect(e)}"
      )

      {0, 0}
  end

  @impl true
  def init([]) do
    {:ok,
     %{
       current_tier: nil,
       last_system_memory: nil,
       memsup_warned: false,
       cgroup_limit: read_cgroup_limit()
     }, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, state) do
    state = poll_and_update(state)
    schedule_tick()
    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    state = poll_and_update(state)
    schedule_tick()
    {:noreply, state}
  end

  defp poll_and_update(state) do
    {free, total} = read_free_bytes()
    state = update_budget(state, total)

    case total do
      0 ->
        # Log once per GenServer lifetime so operators know memsup is not providing data.
        if state.memsup_warned do
          state
        else
          Logger.warning(
            "[MemoryPressure] :memsup returned total_memory=0 — is :os_mon started? " <>
              "Adaptive window will not activate."
          )

          %{state | memsup_warned: true}
        end

      _ ->
        # Update the dashboard's raw memory reading in persistent_term.
        # Gate on a >1 MB delta to avoid triggering a global GC scan on every
        # 5-second tick; this is independent of the window-tier check below.
        # persistent_term.put triggers GC whenever the value changes, so
        # writing on minor fluctuations would cause GC every ~5 seconds.
        state =
          if abs(free - elem(state.last_system_memory || {0, 0}, 0)) > 1_048_576 do
            :persistent_term.put(@memory_term_key, {free, total})
            %{state | last_system_memory: {free, total}}
          else
            state
          end

        {tier_threshold, window} = pick_tier(free)

        if window != state.current_tier do
          # Gate the put inside the tier-change branch: :persistent_term.put triggers
          # a global GC pass on all schedulers when the value changes, so we must
          # avoid calling it on every tick when the tier is stable.
          :persistent_term.put(@term_key, window)

          threshold_label =
            if tier_threshold == 0,
              do: "< 256 MB (default)",
              else: "≥#{format_bytes(tier_threshold)}"

          action = if is_nil(state.current_tier), do: "initialized", else: "changed"

          Logger.info(
            "[MemoryPressure] Tier #{action}: available=#{format_bytes(free)} → window=#{format_bytes(window)} (#{threshold_label})"
          )

          :telemetry.execute(
            [:alternera_proxy, :memory_pressure, :tier_changed],
            %{window_bytes: window, available_bytes: free, total_bytes: total},
            %{threshold_bytes: tier_threshold}
          )

          %{state | current_tier: window}
        else
          state
        end
    end
  end

  defp update_budget(state, total) do
    with true <- Defaults.pool_internal(:memory_pressure_budget, true),
         ceiling when ceiling > 0 <- memory_ceiling(state.cgroup_limit, total) do
      rescale_budget(:erlang.memory(:total), ceiling)
    end

    state
  end

  @doc """
  Puts in force the share of the held-bytes budget's limit (`budget`) for
  a VM that uses `used` of the `ceiling` bytes it may use, and logs a
  change. It compares with the budget's own share in force, not one
  remembered here, so a budget that restarted (back at 100 %) is lowered
  again on the next tick. A budget not running (it starts after this
  process, or is restarting) is left for the next tick. The poll calls it
  with the VM's memory; public for tests.
  """
  @spec rescale_budget(non_neg_integer(), pos_integer(), atom()) ::
          :ok | :unchanged | {:error, :not_running}
  def rescale_budget(used, ceiling, budget \\ HeldBytesBudget) do
    current = Map.get(HeldBytesBudget.stats(budget), :scale_percent)
    scale = budget_scale(div(used * 100, ceiling), current)

    if scale == current do
      :unchanged
    else
      with :ok <- HeldBytesBudget.scale_limit(scale, budget) do
        level = if scale == 100, do: :info, else: :warning

        Logger.log(
          level,
          "[MemoryPressure] the VM uses #{format_bytes(used)} of #{format_bytes(ceiling)}: " <>
            "#{scale}% of the held-bytes budget's limit is in force"
        )
      end
    end
  end

  @doc """
  The share of the held-bytes budget's limit in force (percent) when the
  VM uses `used_percent` of the memory it may use.
  """
  @spec budget_scale(non_neg_integer()) :: 1..100
  def budget_scale(used_percent) do
    Enum.find_value(@budget_tiers, 100, fn {threshold, scale} ->
      if used_percent >= threshold, do: scale
    end)
  end

  @doc """
  As `budget_scale/1`, from the share in force now (`current`, nil when
  unknown): a lower share comes in as soon as the VM's share reaches its
  tier, but a share is given back only once the VM's share is
  `@hysteresis_percent` points below the tier's threshold, so a VM
  hovering at a threshold does not flip the budget's limit (each flip a
  `:persistent_term` write, a global GC, and a log line) on every poll.
  """
  @spec budget_scale(non_neg_integer(), 1..100 | nil) :: 1..100
  def budget_scale(used_percent, current) do
    scale = budget_scale(used_percent)

    if is_integer(current) and scale > current,
      do: max(current, budget_scale(used_percent + @hysteresis_percent)),
      else: scale
  end

  @doc """
  The memory the instance may use: the cgroup's limit when it is set and
  below the system's `total`, else `total` (0 when neither is known).
  """
  @spec memory_ceiling(pos_integer() | nil, non_neg_integer()) :: non_neg_integer()
  def memory_ceiling(cgroup, total) when is_integer(cgroup) and (total == 0 or cgroup < total),
    do: cgroup

  def memory_ceiling(_cgroup, total), do: total

  # The cgroup's memory limit, read once: "max" (v2) or a v1 figure near
  # the largest integer is no limit, and so is a file that is not there
  # (no cgroup, another version).
  defp read_cgroup_limit do
    Enum.find_value(@cgroup_limit_files, fn path ->
      case File.read(path) do
        {:ok, text} ->
          case Integer.parse(String.trim(text)) do
            {limit, _rest} when limit > 0 and limit < 1 <<< 60 -> limit
            _no_limit -> nil
          end

        {:error, :enoent} ->
          nil

        {:error, reason} ->
          Logger.warning(
            "[MemoryPressure] cannot read the cgroup memory limit at #{path}: " <>
              "#{inspect(reason)}; the system's total memory is used"
          )

          nil
      end
    end)
  end

  defp pick_tier(free_bytes) do
    Enum.find(@tiers, @default_tier, fn {threshold, _} -> free_bytes >= threshold end)
  end

  defp schedule_tick do
    Process.send_after(self(), :tick, poll_interval_ms())
  end

  defp format_bytes(65_535), do: "65535 B (H2 default)"
  defp format_bytes(bytes) when bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 1)} MB"
  defp format_bytes(bytes) when bytes >= 1_024, do: "#{Float.round(bytes / 1_024, 1)} KB"
  defp format_bytes(bytes), do: "#{bytes} B"
end
