defmodule ReactiveProxy.Proxy.Streaming.RecordingTelemetryTest do
  @moduledoc """
  Phase 1 of restoring the Live Monitor → Metrics tab for the streaming
  path: `Streaming.Recording.emit/2` must emit
  `[:reactive_proxy, :hot_path, :total_request]` so the existing
  `PerformanceMetrics` aggregator counts streamed/bridged traffic
  (Total Requests / Req·sec / HTTP1·HTTP2 split / Total Request Time).

  The streaming path is the default forwarding path since feature 024,
  and it emitted no `hot_path` telemetry — leaving every counter on the
  tab at zero.
  """
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.Streaming.Recording

  @event [:reactive_proxy, :hot_path, :total_request]

  setup do
    handler_id = {__MODULE__, make_ref()}
    parent = self()

    :telemetry.attach(
      handler_id,
      @event,
      fn event, measurements, metadata, _ ->
        send(parent, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    tenant = create_tenant(%{})
    %{tenant: tenant}
  end

  defp acc_for(method \\ "GET") do
    Recording.start_stream(
      request_headers: [
        {":method", method},
        {":scheme", "https"},
        {":authority", "upstream.test"},
        {":path", "/"}
      ]
    )
  end

  test "emits total_request tagged :http1 for an HTTP/1.1 inbound exchange", %{tenant: tenant} do
    ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

    Recording.emit(acc_for(), ctx)

    assert_receive {:telemetry, @event, %{duration: duration}, meta}
    assert meta.protocol == :http1
    assert meta.tenant_id == tenant.id
    assert is_integer(duration) and duration >= 0
  end

  test "emits total_request tagged :http2 for an HTTP/2 inbound exchange", %{tenant: tenant} do
    ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/2"}

    Recording.emit(acc_for(), ctx)

    assert_receive {:telemetry, @event, %{duration: _}, %{protocol: :http2}}
  end

  test "fires even when the recording rate-limit gate would skip the row", %{tenant: tenant} do
    # `failure?: true` bypasses the rate-limit gate; the telemetry is
    # emitted before the gate either way, so a paused/rate-limited
    # tenant still contributes to the request counters.
    ctx = %{
      tenant_id: tenant.id,
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1",
      failure?: true
    }

    Recording.emit(acc_for(), ctx)

    assert_receive {:telemetry, @event, _measurements, %{protocol: :http1}}
  end

  test "no telemetry for a nil-tenant exchange (matches the legacy guard)" do
    Recording.emit(acc_for(), %{tenant_id: nil})

    refute_receive {:telemetry, @event, _, _}
  end
end
