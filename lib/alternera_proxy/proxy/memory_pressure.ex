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
  """

  use GenServer
  require Logger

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
    {:ok, %{current_tier: nil, last_system_memory: nil, memsup_warned: false}, {:continue, :tick}}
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
