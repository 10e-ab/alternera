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
