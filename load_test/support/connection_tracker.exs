# Connection tracking modules for load testing
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.ConnectionTracker.Http1 do
  @moduledoc """
  Tracks HTTP/1.1 connection reuse for load testing.

  Uses manual tracking from the HTTP/1.1 client which uses Mint directly:
  - increment_new() called when a new connection is opened
  - increment_reused() called when a request reuses an existing connection
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{reused: 0, new: 0} end, name: __MODULE__)
  end

  def reset do
    Agent.update(__MODULE__, fn _ -> %{reused: 0, new: 0} end)
  end

  def increment_reused do
    Agent.update(__MODULE__, fn state -> %{state | reused: state.reused + 1} end)
  end

  def increment_new do
    Agent.update(__MODULE__, fn state -> %{state | new: state.new + 1} end)
  end

  def get_stats do
    state = Agent.get(__MODULE__, & &1)

    reused_count = state.reused
    new_conn_count = state.new
    total_conn_uses = reused_count + new_conn_count

    reuse_rate =
      if total_conn_uses > 0, do: Float.round(reused_count / total_conn_uses * 100, 1), else: 0.0

    %{
      conn_reused: reused_count,
      conn_new: new_conn_count,
      conn_reuse_rate: reuse_rate
    }
  end

  # No telemetry handlers needed - tracking is done manually from Http1Client
  def attach_telemetry, do: :ok
  def detach_telemetry, do: :ok
end

defmodule LoadTest.ConnectionTracker.Http2 do
  @moduledoc """
  Tracks HTTP/2 connection and stream statistics.

  Uses manual tracking from the HTTP/2 client which uses Mint directly:
  - increment_connections() called when a new connection is opened
  - increment_requests() called for each stream/request
  - add_request_time() called with request duration

  HTTP/2 differs from HTTP/1.1:
  - Multiple requests multiplex over a single connection
  - Tracks connections, streams (requests), and multiplexing ratio
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(
      fn -> %{connections: 0, requests: 0, errors: 0, request_times: []} end,
      name: __MODULE__
    )
  end

  def reset do
    Agent.update(__MODULE__, fn _ ->
      %{connections: 0, requests: 0, errors: 0, request_times: []}
    end)
  end

  def increment_connections do
    Agent.update(__MODULE__, fn state -> %{state | connections: state.connections + 1} end)
  end

  def increment_requests do
    Agent.update(__MODULE__, fn state -> %{state | requests: state.requests + 1} end)
  end

  def increment_errors do
    Agent.update(__MODULE__, fn state ->
      %{state | errors: state.errors + 1}
    end)
  end

  def add_request_time(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | request_times: [duration_ms | state.request_times]}
    end)
  end

  def get_stats do
    state = Agent.get(__MODULE__, & &1)

    request_stats = LoadTest.Common.calculate_percentiles(state.request_times)

    # Calculate multiplexing ratio (requests per connection)
    multiplex_ratio =
      if state.connections > 0 do
        Float.round(state.requests / state.connections, 1)
      else
        0.0
      end

    %{
      h2_connections: state.connections,
      h2_requests: state.requests,
      h2_multiplex_ratio: multiplex_ratio,
      h2_request_avg: request_stats.avg,
      h2_request_p95: request_stats.p95
    }
  end

  # No telemetry handlers needed - tracking is done manually from Http2Client
  def attach_telemetry, do: :ok
  def detach_telemetry, do: :ok
end

defmodule LoadTest.ConnectionTracker.WebSocket do
  @moduledoc """
  Tracks WebSocket connection and message statistics.

  WebSocket metrics:
  - Connection establishment time (upgrade handshake)
  - Message round-trip time (RTT)
  - Connection success/failure rate

  The load test client tracks metrics manually since it controls both ends.
  Telemetry handlers are attached to observe the proxy's perspective when
  running in proxy mode (useful for validation and debugging).
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(
      fn ->
        %{
          # Client-side metrics (tracked manually)
          connections: 0,
          failed: 0,
          messages: 0,
          connect_times: [],
          rtt_times: [],
          # Proxy-side metrics (from telemetry, only when using proxy)
          proxy_upgrades: 0,
          proxy_upgrade_times: [],
          proxy_upgrade_failed: 0,
          proxy_messages_in: 0,
          proxy_messages_out: 0,
          proxy_bytes_in: 0,
          proxy_bytes_out: 0,
          proxy_closed: 0
        }
      end,
      name: __MODULE__
    )
  end

  def reset do
    Agent.update(__MODULE__, fn _ ->
      %{
        connections: 0,
        failed: 0,
        messages: 0,
        connect_times: [],
        rtt_times: [],
        proxy_upgrades: 0,
        proxy_upgrade_times: [],
        proxy_upgrade_failed: 0,
        proxy_messages_in: 0,
        proxy_messages_out: 0,
        proxy_bytes_in: 0,
        proxy_bytes_out: 0,
        proxy_closed: 0
      }
    end)
  end

  # Client-side tracking (called manually from load test client)
  def increment_connections do
    Agent.update(__MODULE__, fn state -> %{state | connections: state.connections + 1} end)
  end

  def increment_failed do
    Agent.update(__MODULE__, fn state -> %{state | failed: state.failed + 1} end)
  end

  def increment_messages do
    Agent.update(__MODULE__, fn state -> %{state | messages: state.messages + 1} end)
  end

  def add_connect_time(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | connect_times: [duration_ms | state.connect_times]}
    end)
  end

  def add_rtt(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | rtt_times: [duration_ms | state.rtt_times]}
    end)
  end

  # Proxy-side tracking (from telemetry handlers). Durations are MICROSECONDS:
  # the streaming WebSocket events report `duration_us`, unlike the legacy
  # `websocket.*` events (millisecond `duration`) they replaced.
  def record_proxy_upgrade(duration_us) do
    Agent.update(__MODULE__, fn state ->
      %{
        state
        | proxy_upgrades: state.proxy_upgrades + 1,
          proxy_upgrade_times: [duration_us | state.proxy_upgrade_times]
      }
    end)
  end

  def record_proxy_upgrade_failed do
    Agent.update(__MODULE__, fn state ->
      %{state | proxy_upgrade_failed: state.proxy_upgrade_failed + 1}
    end)
  end

  # Counts only. Bytes come from the session-stop event instead: the message
  # event is NOT emitted when WebSocket recording is disabled for the tenant,
  # so counting bytes here would under-report exactly when recording is off.
  def record_proxy_message(direction, count) do
    Agent.update(__MODULE__, fn state ->
      case direction do
        :c2u -> Map.update!(state, :proxy_messages_in, &(&1 + count))
        :u2c -> Map.update!(state, :proxy_messages_out, &(&1 + count))
        _ -> state
      end
    end)
  end

  # One relayed session finished. `bytes_c2u`/`bytes_u2c` are the relay's own
  # byte accounting and are always reported, recording on or off.
  def record_proxy_session_stop(bytes_c2u, bytes_u2c) do
    Agent.update(__MODULE__, fn state ->
      state
      |> Map.update!(:proxy_closed, &(&1 + 1))
      |> Map.update!(:proxy_bytes_in, &(&1 + bytes_c2u))
      |> Map.update!(:proxy_bytes_out, &(&1 + bytes_u2c))
    end)
  end

  def get_stats do
    state = Agent.get(__MODULE__, & &1)

    connect_stats = LoadTest.Common.calculate_percentiles(state.connect_times)
    rtt_stats = LoadTest.Common.calculate_percentiles(state.rtt_times)
    proxy_upgrade_stats = LoadTest.Common.calculate_percentiles(state.proxy_upgrade_times)

    %{
      # Client-side metrics
      ws_connections: state.connections,
      ws_failed: state.failed,
      ws_messages: state.messages,
      ws_connect_avg: connect_stats.avg,
      ws_connect_min: connect_stats.min,
      ws_connect_max: connect_stats.max,
      ws_connect_p95: connect_stats.p95,
      ws_rtt_avg: rtt_stats.avg,
      ws_rtt_min: rtt_stats.min,
      ws_rtt_max: rtt_stats.max,
      ws_rtt_p95: rtt_stats.p95,
      # Proxy-side metrics (from telemetry). Upgrade timings are MICROSECONDS —
      # the key names say so because the legacy events they replaced reported
      # milliseconds under the old, unsuffixed names.
      proxy_upgrades: state.proxy_upgrades,
      proxy_upgrade_avg_us: proxy_upgrade_stats.avg,
      proxy_upgrade_p95_us: proxy_upgrade_stats.p95,
      proxy_upgrade_failed: state.proxy_upgrade_failed,
      proxy_messages_in: state.proxy_messages_in,
      proxy_messages_out: state.proxy_messages_out,
      proxy_bytes_in: state.proxy_bytes_in,
      proxy_bytes_out: state.proxy_bytes_out,
      proxy_closed: state.proxy_closed
      # NO per-message forward latency. It came from a `forward_latency`
      # measurement on the legacy `websocket.message` event; the streaming
      # message event carries only count and bytes, and the 033 contract
      # forbids new work inside `direction_loop/6` to rebuild it. Rather than
      # keep a column that can only ever be zero, it is retired — same call as
      # the Observatory's `server_h*_overhead_*` metrics.
    }
  end

  # Telemetry handler functions (for observing proxy metrics)
  def handle_upgrade(_event, measurements, _metadata, _config) do
    record_proxy_upgrade(Map.get(measurements, :duration_us, 0))
  end

  def handle_upgrade_failed(_event, _measurements, _metadata, _config) do
    record_proxy_upgrade_failed()
  end

  def handle_message(_event, measurements, metadata, _config) do
    record_proxy_message(
      Map.get(metadata, :direction, :unknown),
      Map.get(measurements, :count, 1)
    )
  end

  def handle_session_stop(_event, measurements, _metadata, _config) do
    record_proxy_session_stop(
      Map.get(measurements, :bytes_c2u, 0),
      Map.get(measurements, :bytes_u2c, 0)
    )
  end

  # The streaming WebSocket events (feature 033). These replaced the legacy
  # `[:alternera_proxy, :websocket, :*]` events, whose emitters went away with
  # the legacy WebSocket handler in feature 024 — every proxy-side column here
  # had been reporting zero since. `websocket.rejected` has no successor;
  # refusals arrive as `upgrade.failed`.
  def attach_telemetry do
    :telemetry.attach(
      "ws-load-test-upgrade",
      [:alternera_proxy, :streaming, :websocket, :upgrade, :stop],
      &__MODULE__.handle_upgrade/4,
      nil
    )

    :telemetry.attach(
      "ws-load-test-upgrade-failed",
      [:alternera_proxy, :streaming, :websocket, :upgrade, :failed],
      &__MODULE__.handle_upgrade_failed/4,
      nil
    )

    :telemetry.attach(
      "ws-load-test-message",
      [:alternera_proxy, :streaming, :websocket, :message],
      &__MODULE__.handle_message/4,
      nil
    )

    :telemetry.attach(
      "ws-load-test-session-stop",
      [:alternera_proxy, :streaming, :websocket, :session, :stop],
      &__MODULE__.handle_session_stop/4,
      nil
    )
  end

  def detach_telemetry do
    :telemetry.detach("ws-load-test-upgrade")
    :telemetry.detach("ws-load-test-upgrade-failed")
    :telemetry.detach("ws-load-test-message")
    :telemetry.detach("ws-load-test-session-stop")
  end
end
