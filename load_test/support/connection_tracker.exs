# Connection tracking modules for load testing
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.ConnectionTracker.Http1 do
  @moduledoc """
  Tracks Finch connection reuse and queue times via telemetry events for HTTP/1.1.

  - [:finch, :connect, :start] fires ONLY for new connections (not when reusing)
  - [:finch, :reused_connection] fires when an existing connection is reused
  - [:finch, :queue, :stop] includes queue duration (time waiting for connection)
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{reused: 0, new: 0, queue_times: []} end, name: __MODULE__)
  end

  def reset do
    Agent.update(__MODULE__, fn _ -> %{reused: 0, new: 0, queue_times: []} end)
  end

  def increment_reused do
    Agent.update(__MODULE__, fn state -> %{state | reused: state.reused + 1} end)
  end

  def increment_new do
    Agent.update(__MODULE__, fn state -> %{state | new: state.new + 1} end)
  end

  def add_queue_time(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | queue_times: [duration_ms | state.queue_times]}
    end)
  end

  def get_stats do
    state = Agent.get(__MODULE__, & &1)
    queue_times = state.queue_times

    queue_stats =
      if length(queue_times) > 0 do
        sorted = Enum.sort(queue_times)

        %{
          avg: Float.round(Enum.sum(queue_times) / length(queue_times), 1),
          min: List.first(sorted),
          max: List.last(sorted),
          p95: Enum.at(sorted, round(length(sorted) * 0.95) - 1) || 0
        }
      else
        %{avg: 0, min: 0, max: 0, p95: 0}
      end

    # Connection reuse from Finch telemetry
    reused_count = state.reused
    new_conn_count = state.new
    total_conn_uses = reused_count + new_conn_count

    reuse_rate =
      if total_conn_uses > 0, do: Float.round(reused_count / total_conn_uses * 100, 1), else: 0.0

    %{
      conn_reused: reused_count,
      conn_new: new_conn_count,
      conn_reuse_rate: reuse_rate,
      queue_avg: queue_stats.avg,
      queue_min: queue_stats.min,
      queue_max: queue_stats.max,
      queue_p95: queue_stats.p95
    }
  end

  # Telemetry handler functions (must be public for module capture)
  def handle_new_conn(_event, _measurements, _metadata, _config) do
    increment_new()
  end

  def handle_reused_conn(_event, _measurements, _metadata, _config) do
    increment_reused()
  end

  def handle_queue_stop(_event, measurements, _metadata, _config) do
    if duration = measurements[:duration] do
      add_queue_time(duration)
    end
  end

  def attach_telemetry do
    # Track new connections - fires ONLY when opening a new connection
    :telemetry.attach(
      "load-test-new-conn",
      [:finch, :connect, :start],
      &__MODULE__.handle_new_conn/4,
      nil
    )

    # Track reused connections - fires when an existing HTTP1 connection is reused
    :telemetry.attach(
      "load-test-reused-conn",
      [:finch, :reused_connection],
      &__MODULE__.handle_reused_conn/4,
      nil
    )

    # Track queue times - how long requests wait for a connection
    :telemetry.attach(
      "load-test-queue-stop",
      [:finch, :queue, :stop],
      &__MODULE__.handle_queue_stop/4,
      nil
    )
  end

  def detach_telemetry do
    :telemetry.detach("load-test-new-conn")
    :telemetry.detach("load-test-reused-conn")
    :telemetry.detach("load-test-queue-stop")
  end
end

defmodule LoadTest.ConnectionTracker.Http2 do
  @moduledoc """
  Tracks HTTP/2 connection and stream statistics.

  HTTP/2 differs from HTTP/1.1:
  - Multiple requests multiplex over a single connection
  - Tracks connections, streams (requests), and multiplexing ratio
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(
      fn ->
        %{
          connections: 0,
          requests: 0,
          connect_times: [],
          request_times: [],
          send_bytes: 0,
          recv_bytes: 0
        }
      end,
      name: __MODULE__
    )
  end

  def reset do
    Agent.update(__MODULE__, fn _ ->
      %{
        connections: 0,
        requests: 0,
        connect_times: [],
        request_times: [],
        send_bytes: 0,
        recv_bytes: 0
      }
    end)
  end

  def increment_connections do
    Agent.update(__MODULE__, fn state -> %{state | connections: state.connections + 1} end)
  end

  def increment_requests do
    Agent.update(__MODULE__, fn state -> %{state | requests: state.requests + 1} end)
  end

  def add_connect_time(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | connect_times: [duration_ms | state.connect_times]}
    end)
  end

  def add_request_time(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | request_times: [duration_ms | state.request_times]}
    end)
  end

  def add_send_bytes(bytes) when is_integer(bytes) do
    Agent.update(__MODULE__, fn state ->
      %{state | send_bytes: state.send_bytes + bytes}
    end)
  end

  def add_recv_bytes(bytes) when is_integer(bytes) do
    Agent.update(__MODULE__, fn state ->
      %{state | recv_bytes: state.recv_bytes + bytes}
    end)
  end

  def get_stats do
    state = Agent.get(__MODULE__, & &1)

    connect_stats = LoadTest.Common.calculate_percentiles(state.connect_times)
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
      h2_connect_avg: connect_stats.avg,
      h2_connect_p95: connect_stats.p95,
      h2_request_avg: request_stats.avg,
      h2_request_p95: request_stats.p95,
      h2_send_bytes: state.send_bytes,
      h2_recv_bytes: state.recv_bytes
    }
  end

  # Telemetry handler functions (must be public for module capture)
  def handle_connect_stop(_event, measurements, _metadata, _config) do
    increment_connections()

    if duration = measurements[:duration] do
      add_connect_time(duration)
    end
  end

  def handle_request_stop(_event, measurements, _metadata, _config) do
    increment_requests()

    if duration = measurements[:duration] do
      add_request_time(duration)
    end
  end

  def handle_send_stop(_event, measurements, _metadata, _config) do
    if bytes = measurements[:body_byte_size] do
      add_send_bytes(bytes)
    end
  end

  def handle_recv_stop(_event, measurements, _metadata, _config) do
    if bytes = measurements[:body_byte_size] do
      add_recv_bytes(bytes)
    end
  end

  def attach_telemetry do
    # Track new connections
    :telemetry.attach(
      "h2-load-test-connect-stop",
      [:finch, :connect, :stop],
      &__MODULE__.handle_connect_stop/4,
      nil
    )

    # Track HTTP/2 request completion (each stream)
    :telemetry.attach(
      "h2-load-test-request-stop",
      [:finch, :request, :stop],
      &__MODULE__.handle_request_stop/4,
      nil
    )

    # Track data sent
    :telemetry.attach(
      "h2-load-test-send-stop",
      [:finch, :send, :stop],
      &__MODULE__.handle_send_stop/4,
      nil
    )

    # Track data received
    :telemetry.attach(
      "h2-load-test-recv-stop",
      [:finch, :recv, :stop],
      &__MODULE__.handle_recv_stop/4,
      nil
    )
  end

  def detach_telemetry do
    :telemetry.detach("h2-load-test-connect-stop")
    :telemetry.detach("h2-load-test-request-stop")
    :telemetry.detach("h2-load-test-send-stop")
    :telemetry.detach("h2-load-test-recv-stop")
  end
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
          proxy_closed: 0,
          proxy_rejected: 0,
          # Proxy forward latency (overhead per message)
          proxy_forward_latency_c2s: [],
          proxy_forward_latency_s2c: []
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
        proxy_closed: 0,
        proxy_rejected: 0,
        proxy_forward_latency_c2s: [],
        proxy_forward_latency_s2c: []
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

  # Proxy-side tracking (from telemetry handlers)
  def record_proxy_upgrade(duration_ms) do
    Agent.update(__MODULE__, fn state ->
      %{
        state
        | proxy_upgrades: state.proxy_upgrades + 1,
          proxy_upgrade_times: [duration_ms | state.proxy_upgrade_times]
      }
    end)
  end

  def record_proxy_upgrade_failed do
    Agent.update(__MODULE__, fn state ->
      %{state | proxy_upgrade_failed: state.proxy_upgrade_failed + 1}
    end)
  end

  def record_proxy_message(direction, count, bytes, forward_latency \\ nil) do
    Agent.update(__MODULE__, fn state ->
      case direction do
        :client_to_server ->
          state
          |> Map.update!(:proxy_messages_in, &(&1 + count))
          |> Map.update!(:proxy_bytes_in, &(&1 + bytes))
          |> maybe_add_latency(:proxy_forward_latency_c2s, forward_latency)

        :server_to_client ->
          state
          |> Map.update!(:proxy_messages_out, &(&1 + count))
          |> Map.update!(:proxy_bytes_out, &(&1 + bytes))
          |> maybe_add_latency(:proxy_forward_latency_s2c, forward_latency)

        _ ->
          state
      end
    end)
  end

  defp maybe_add_latency(state, _key, nil), do: state

  defp maybe_add_latency(state, key, latency) do
    Map.update!(state, key, &[latency | &1])
  end

  def record_proxy_closed do
    Agent.update(__MODULE__, fn state ->
      %{state | proxy_closed: state.proxy_closed + 1}
    end)
  end

  def record_proxy_rejected do
    Agent.update(__MODULE__, fn state ->
      %{state | proxy_rejected: state.proxy_rejected + 1}
    end)
  end

  def get_stats do
    state = Agent.get(__MODULE__, & &1)

    connect_stats = LoadTest.Common.calculate_percentiles(state.connect_times)
    rtt_stats = LoadTest.Common.calculate_percentiles(state.rtt_times)
    proxy_upgrade_stats = LoadTest.Common.calculate_percentiles(state.proxy_upgrade_times)

    # Calculate forward latency stats (proxy overhead per message)
    c2s_latency_stats = LoadTest.Common.calculate_percentiles(state.proxy_forward_latency_c2s)
    s2c_latency_stats = LoadTest.Common.calculate_percentiles(state.proxy_forward_latency_s2c)
    all_latencies = state.proxy_forward_latency_c2s ++ state.proxy_forward_latency_s2c
    combined_latency_stats = LoadTest.Common.calculate_percentiles(all_latencies)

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
      # Proxy-side metrics (from telemetry)
      proxy_upgrades: state.proxy_upgrades,
      proxy_upgrade_avg: proxy_upgrade_stats.avg,
      proxy_upgrade_p95: proxy_upgrade_stats.p95,
      proxy_upgrade_failed: state.proxy_upgrade_failed,
      proxy_messages_in: state.proxy_messages_in,
      proxy_messages_out: state.proxy_messages_out,
      proxy_bytes_in: state.proxy_bytes_in,
      proxy_bytes_out: state.proxy_bytes_out,
      proxy_closed: state.proxy_closed,
      proxy_rejected: state.proxy_rejected,
      # Proxy forward latency (overhead per message in microseconds)
      proxy_overhead_c2s_avg: c2s_latency_stats.avg,
      proxy_overhead_c2s_p95: c2s_latency_stats.p95,
      proxy_overhead_s2c_avg: s2c_latency_stats.avg,
      proxy_overhead_s2c_p95: s2c_latency_stats.p95,
      proxy_overhead_combined_avg: combined_latency_stats.avg,
      proxy_overhead_combined_p95: combined_latency_stats.p95
    }
  end

  # Telemetry handler functions (for observing proxy metrics)
  def handle_upgrade(_event, measurements, _metadata, _config) do
    duration_ms = Map.get(measurements, :duration, 0)
    record_proxy_upgrade(duration_ms)
  end

  def handle_upgrade_failed(_event, _measurements, _metadata, _config) do
    record_proxy_upgrade_failed()
  end

  def handle_message(_event, measurements, metadata, _config) do
    direction = Map.get(metadata, :direction, :unknown)
    count = Map.get(measurements, :count, 1)
    bytes = Map.get(measurements, :bytes, 0)
    forward_latency = Map.get(measurements, :forward_latency)
    record_proxy_message(direction, count, bytes, forward_latency)
  end

  def handle_closed(_event, _measurements, _metadata, _config) do
    record_proxy_closed()
  end

  def handle_rejected(_event, _measurements, _metadata, _config) do
    record_proxy_rejected()
  end

  def attach_telemetry do
    # Attach to proxy WebSocket telemetry events
    :telemetry.attach(
      "ws-load-test-upgrade",
      [:reactive_proxy, :websocket, :upgrade],
      &__MODULE__.handle_upgrade/4,
      nil
    )

    :telemetry.attach(
      "ws-load-test-upgrade-failed",
      [:reactive_proxy, :websocket, :upgrade_failed],
      &__MODULE__.handle_upgrade_failed/4,
      nil
    )

    :telemetry.attach(
      "ws-load-test-message",
      [:reactive_proxy, :websocket, :message],
      &__MODULE__.handle_message/4,
      nil
    )

    :telemetry.attach(
      "ws-load-test-closed",
      [:reactive_proxy, :websocket, :closed],
      &__MODULE__.handle_closed/4,
      nil
    )

    :telemetry.attach(
      "ws-load-test-rejected",
      [:reactive_proxy, :websocket, :rejected],
      &__MODULE__.handle_rejected/4,
      nil
    )
  end

  def detach_telemetry do
    :telemetry.detach("ws-load-test-upgrade")
    :telemetry.detach("ws-load-test-upgrade-failed")
    :telemetry.detach("ws-load-test-message")
    :telemetry.detach("ws-load-test-closed")
    :telemetry.detach("ws-load-test-rejected")
  end
end
