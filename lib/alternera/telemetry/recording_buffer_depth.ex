defmodule Alternera.Telemetry.RecordingBufferDepth do
  @moduledoc """
  Measure-first step for the recording-backpressure decision
  (docs/design/WS_RECORDER_DROP_RETHINK.md, L4): before building any watermark
  machinery, make the recording queues OBSERVABLE so load tests tell us
  whether unbounded growth is even reachable after L1 (retry, crash-safe
  tables) and L3 (de-singletoned WS pipeline).

  Every second this samples, for each recording buffer:

    * `queued`  — rows in its ETS buffer table (accepted, awaiting flush)
    * `mailbox` — the buffer process's message_queue_len (casts not yet
      processed; the currently-unbounded point under extreme load)

  and emits `[:alternera, :recording_buffer, :depth]` per buffer,
  tracks high-water maxima, and logs a throttled warning when a buffer's
  total depth crosses `@alert_depth`. `stats/0` returns current + maxima
  (query via tidewave/remote shell during or after a load test); `reset/0`
  clears the maxima to bracket a test run.

  The same tick has `RecordingOutage.announce_shed/1` tell the monitor what
  this node's tenants shed while the recording database is away.

  Deliberately NOT a control mechanism — it observes and reports only.
  """

  use GenServer

  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.RecordingOutage
  require Logger

  @sample_interval_ms 1_000

  # Depth (queued + mailbox) at which a buffer is worth shouting about.
  # Purely an observability threshold — nothing is throttled or dropped.
  @alert_depth 5_000

  # {label, registered process module, ETS buffer table}; the pipelines' and
  # the tests' executions come from their hooks (`buffers/0`).
  @buffers [
    {:exchange_buffer, Alternera.Proxy.ExchangeBuffer, :exchange_buffer},
    {:connection_buffer, Alternera.Proxy.ConnectionBuffer, :connection_buffer},
    {:websocket_message_buffer, Alternera.Proxy.WebSocketMessageBuffer,
     :websocket_message_buffer},
    {:websocket_session_buffer, Alternera.Proxy.WebSocketSessionBuffer, :websocket_session_buffer}
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Current depths and the high-water maxima observed since start/reset.
  """
  def stats do
    GenServer.call(__MODULE__, :stats)
  catch
    :exit, _ -> %{}
  end

  @doc """
  Clear the high-water maxima (call before a load-test run to bracket it).
  """
  def reset do
    GenServer.call(__MODULE__, :reset)
  catch
    :exit, _ -> :ok
  end

  defp buffers, do: [PipelineHook.recording_buffer(), TestHook.recording_buffer() | @buffers]

  @doc false
  # One snapshot of every buffer's depth. Pure read — public for tests.
  def sample do
    Map.new(buffers(), fn {label, module, table} ->
      queued =
        case :ets.whereis(table) do
          :undefined -> 0
          _ -> :ets.info(table, :size)
        end

      mailbox =
        case Process.whereis(module) do
          nil ->
            0

          pid ->
            case Process.info(pid, :message_queue_len) do
              {:message_queue_len, len} -> len
              nil -> 0
            end
        end

      {label, %{queued: queued, mailbox: mailbox}}
    end)
  end

  @impl true
  def init(_opts) do
    schedule_sample()
    {:ok, %{maxima: %{}, alerted: MapSet.new(), announced: []}}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    {:reply, %{current: sample(), maxima: state.maxima}, state}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | maxima: %{}, alerted: MapSet.new()}}
  end

  @impl true
  def handle_info(:sample, state) do
    snapshot = sample()

    state =
      Enum.reduce(snapshot, state, fn {label, %{queued: queued, mailbox: mailbox}}, acc ->
        depth = queued + mailbox

        :telemetry.execute(
          [:alternera, :recording_buffer, :depth],
          %{queued: queued, mailbox: mailbox, depth: depth},
          %{buffer: label}
        )

        acc
        |> track_max(label, queued, mailbox, depth)
        |> maybe_alert(label, queued, mailbox, depth)
      end)

    schedule_sample()
    {:noreply, %{state | announced: RecordingOutage.announce_shed(state.announced)}}
  end

  defp track_max(state, label, queued, mailbox, depth) do
    maxima =
      Map.update(
        state.maxima,
        label,
        %{queued: queued, mailbox: mailbox, depth: depth},
        fn m ->
          %{
            queued: max(m.queued, queued),
            mailbox: max(m.mailbox, mailbox),
            depth: max(m.depth, depth)
          }
        end
      )

    %{state | maxima: maxima}
  end

  # Warn once per excursion above @alert_depth; re-arm when the buffer
  # drops back below. Observability only — nothing is throttled.
  defp maybe_alert(state, label, queued, mailbox, depth) do
    cond do
      depth >= @alert_depth and not MapSet.member?(state.alerted, label) ->
        Logger.warning(
          "[RecordingBufferDepth] #{label} depth #{depth} " <>
            "(queued=#{queued} mailbox=#{mailbox}) crossed #{@alert_depth} — " <>
            "recording is falling behind the DB drain (nothing is dropped; " <>
            "see docs/design/WS_RECORDER_DROP_RETHINK.md measure-first)"
        )

        %{state | alerted: MapSet.put(state.alerted, label)}

      depth < @alert_depth and MapSet.member?(state.alerted, label) ->
        Logger.info("[RecordingBufferDepth] #{label} depth back below #{@alert_depth} (#{depth})")
        %{state | alerted: MapSet.delete(state.alerted, label)}

      true ->
        state
    end
  end

  defp schedule_sample do
    Process.send_after(self(), :sample, @sample_interval_ms)
  end
end
