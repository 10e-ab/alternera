defmodule AlterneraProxy.Integration.ReverseProxyTraceTest do
  @moduledoc """
  The HTTP/1.1 reverse door adopts a valid `traceparent`'s trace-id as the
  exchange's trace (`Proxy.TraceContext`, spec 054 FR-003) and forwards the
  client's head as it came. The forward door's cases are in
  `test/alternera_proxy/proxy/streaming/h1_pool_forwarder_trace_test.exs`;
  this door routes by a site in `SiteCache`, so it needs a real site and
  listener.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP
  alias AlterneraProxy.TrafficRepo

  @traceparent "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
  @trace_uuid "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

  setup do
    tenant =
      RP.create_reverse_tenant!(%{name: "Reverse Trace #{System.unique_integer([:positive])}"})

    upstream = RP.start_upstream!()
    host = RP.unique_hostname("trace")
    {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

    RP.create_reverse_site!(tenant,
      hostnames: [host],
      upstream_port: upstream.port,
      server_certificate_id: cert.id
    )

    %{http_port: http_port} = RP.start_reverse_listeners!()

    %{tenant: tenant, host: host, http_port: http_port, upstream: upstream}
  end

  defp send_get(ctx, path, extra_header_lines) do
    request =
      "GET #{path} HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
        Enum.map_join(extra_header_lines, &(&1 <> "\r\n")) <> "Connection: close\r\n\r\n"

    assert {:ok, %{status: 200}} = RP.raw_h1_request(ctx.http_port, request)
  end

  defp trace_of(tenant_id, path) do
    assert_eventually(
      fn ->
        assert {:ok, %{rows: [[trace_id]]}} =
                 TrafficRepo.query(
                   "SELECT trace_id FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
                   [Ecto.UUID.dump!(tenant_id), "%" <> path]
                 )

        trace_id && Ecto.UUID.load!(trace_id)
      end,
      timeout: 10_000
    )
  end

  test "a valid traceparent's trace-id is the row's trace, and the field is forwarded as sent",
       ctx do
    line = "TraceParent: #{@traceparent}"
    send_get(ctx, "/trace-valid", [line, "TraceState: vendor=abc"])

    assert trace_of(ctx.tenant.id, "/trace-valid") == @trace_uuid

    [forwarded] = RP.upstream_requests(ctx.upstream)
    lines = String.split(forwarded, "\r\n")
    assert line in lines
    assert "TraceState: vendor=abc" in lines
  end

  test "an invalid traceparent is not adopted and is forwarded as sent", ctx do
    line = "traceparent: 00-00000000000000000000000000000000-00f067aa0ba902b7-01"
    send_get(ctx, "/trace-invalid", [line])

    assert trace_of(ctx.tenant.id, "/trace-invalid") == nil
    assert line in String.split(hd(RP.upstream_requests(ctx.upstream)), "\r\n")
  end

  test "no traceparent leaves the trace nil", ctx do
    send_get(ctx, "/trace-none", [])
    assert trace_of(ctx.tenant.id, "/trace-none") == nil
  end
end
