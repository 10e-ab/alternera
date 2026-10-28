defmodule AlterneraProxy.Proxy.Streaming.RecordingTelemetryTest do
  @moduledoc """
  Phase 1 of restoring the Live Monitor → Metrics tab for the streaming
  path: `Streaming.Recording.emit/2` must emit
  `[:alternera_proxy, :hot_path, :total_request]` so the existing
  `PerformanceMetrics` aggregator counts streamed/bridged traffic
  (Total Requests / Req·sec / HTTP1·HTTP2 split / Total Request Time).

  The streaming path is the default forwarding path since feature 024,
  and it emitted no `hot_path` telemetry — leaving every counter on the
  tab at zero.

  Feature 033 extends the metadata with `status_class` so per-tenant
  response-outcome counters (2xx/3xx/4xx/5xx) can be aggregated from the
  single hot-path emit site (contract C3, additive).
  """
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TelemetryHelpers

  alias AlterneraProxy.Proxy.Streaming.Recording

  @event [:alternera_proxy, :hot_path, :total_request]

  setup do
    ref = attach(@event)
    tenant = create_tenant(%{})
    %{tenant: tenant, ref: ref}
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

  defp acc_with_status(status) do
    Recording.capture_response_headers(acc_for(), [{":status", to_string(status)}])
  end

  test "emits total_request tagged :http1 for an HTTP/1.1 inbound exchange", %{
    tenant: tenant,
    ref: ref
  } do
    ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

    Recording.emit(acc_for(), ctx)

    assert {%{duration: duration}, meta} = assert_event(ref, @event)
    assert meta.protocol == :http1
    assert meta.tenant_id == tenant.id
    assert is_integer(duration) and duration >= 0
  end

  test "emits total_request tagged :http2 for an HTTP/2 inbound exchange", %{
    tenant: tenant,
    ref: ref
  } do
    ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/2"}

    Recording.emit(acc_for(), ctx)

    assert_event(ref, @event, metadata: %{protocol: :http2})
  end

  test "fires even when the recording rate-limit gate would skip the row", %{
    tenant: tenant,
    ref: ref
  } do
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

    assert_event(ref, @event, metadata: %{protocol: :http1})
  end

  test "no telemetry for a nil-tenant exchange (matches the legacy guard)", %{ref: ref} do
    Recording.emit(acc_for(), %{tenant_id: nil})

    refute_event(ref, @event)
  end

  describe "status_class metadata (contract C3)" do
    test "a 200 response is tagged :s2xx", %{tenant: tenant, ref: ref} do
      ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

      Recording.emit(acc_with_status(200), ctx)

      assert_event(ref, @event, metadata: %{status_class: :s2xx})
    end

    test "a 301 response is tagged :s3xx", %{tenant: tenant, ref: ref} do
      ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

      Recording.emit(acc_with_status(301), ctx)

      assert_event(ref, @event, metadata: %{status_class: :s3xx})
    end

    test "a 404 response is tagged :s4xx", %{tenant: tenant, ref: ref} do
      ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/2"}

      Recording.emit(acc_with_status(404), ctx)

      assert_event(ref, @event, metadata: %{status_class: :s4xx})
    end

    test "an upstream 500 is tagged :s5xx", %{tenant: tenant, ref: ref} do
      ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

      Recording.emit(acc_with_status(500), ctx)

      assert_event(ref, @event, metadata: %{status_class: :s5xx})
    end

    test "an exchange with no response status is tagged :none", %{tenant: tenant, ref: ref} do
      ctx = %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

      Recording.emit(acc_for(), ctx)

      assert_event(ref, @event, metadata: %{status_class: :none})
    end
  end
end
