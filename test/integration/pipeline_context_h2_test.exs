defmodule AlterneraProxy.Integration.PipelineContextH2Test do
  @moduledoc """
  Context at the HTTP/2 reverse door (spec 063 FR-021b, FR-022, C15,
  C16, C19), the twin of `PipelineContextH1Test` on the pipelines of
  `AlterneraProxy.ContextPipelines`. The frame helpers are the ones
  `PipelineFlowH2Test` uses.
  """

  # async: false — shared-mode sandbox so the listener's processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Bitwise
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H2FrameRouter
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  setup do
    tenant =
      RP.create_reverse_tenant!(%{name: "Context H2 #{System.unique_integer([:positive])}"})

    host = RP.unique_hostname("context-h2")
    upstream = RP.start_upstream!(body: "upstream-ok")
    {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

    RP.create_reverse_site!(tenant,
      hostnames: [host],
      upstream_port: upstream.port,
      server_certificate_id: cert.id
    )

    %{tls_port: tls_port} = RP.start_reverse_listeners!()

    for attrs <- AlterneraProxy.ContextPipelines.all() do
      insert_pipeline(Map.merge(%{tenant_id: tenant.id, host_pattern: host}, attrs))
    end

    Pipelines.Engine.clear_cache(tenant.id)
    %{host: host, tls_port: tls_port}
  end

  test "the wrapper writes it, the endpoint and the wrapper read it, the outer pipeline does not",
       ctx do
    {status, headers, body} = h2_get(ctx.tls_port, ctx.host, "/ctx/a", [{"x-id", "r1"}])

    assert status == "200"
    assert body == "id=r1"
    assert header_value(headers, "x-endpoint-id") == "r1"
    assert header_value(headers, "x-wrapper-id") == "r1"
    assert header_value(headers, "x-outer-id") == "none"
  end

  test "a request without the header: every reader reads missing", ctx do
    {status, headers, body} = h2_get(ctx.tls_port, ctx.host, "/ctx/a", [])

    assert status == "200"
    assert body == "id="
    assert header_value(headers, "x-endpoint-id") == "none"
    assert header_value(headers, "x-wrapper-id") == "none"
  end

  # ── frame helpers (as `PipelineFlowH2Test`'s) ───────────────────────────

  defp h2_get(tls_port, host, path, extra) do
    {sock, ps} = h2_connect(tls_port, host)
    pair = H2HpackCodecPair.new(4096, 4096)

    headers =
      [{":method", "GET"}, {":scheme", "https"}, {":authority", host}, {":path", path}] ++ extra

    pair = send_request(sock, pair, 1, headers)
    {status, headers, body, _ps, _pair} = read_response(sock, ps, pair, 1)
    :ssl.close(sock)
    {status, headers, body}
  end

  defp h2_connect(tls_port, sni) do
    {:ok, %{transport: :ssl, socket: sock}} =
      RP.open_tls_client(tls_port, sni: sni, alpn: ["h2"])

    assert {:ok, "h2"} = :ssl.negotiated_protocol(sock)
    :ok = :ssl.send(sock, @h2_preface <> encode_frame(0x4, 0, 0, <<>>))
    ps = await_server_settings(sock, peer_state())
    :ok = :ssl.send(sock, encode_frame(0x4, 0x1, 0, <<>>))
    {sock, ps}
  end

  defp await_server_settings(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, false, _kw}, ps} -> ps
      {{:settings, true, _}, ps} -> await_server_settings(sock, ps)
      {{:window_update, _sid, _incr}, ps} -> await_server_settings(sock, ps)
      {{:ping, _ack, _}, ps} -> await_server_settings(sock, ps)
      {other, _ps} -> flunk("expected server SETTINGS, got: #{inspect(other)}")
    end
  end

  defp send_request(sock, pair, stream_id, headers) do
    {:ok, block, pair} = H2HpackCodecPair.encode(pair, headers)
    :ok = :ssl.send(sock, encode_frame(0x1, 0x1 ||| 0x4, stream_id, block))
    pair
  end

  defp read_response(sock, ps, pair, stream_id) do
    case recv_content_frame(sock, ps) do
      {{:headers, ^stream_id, end_stream?, true, block}, ps} ->
        {:ok, headers, pair} = H2HpackCodecPair.decode(pair, block)
        status = header_value(headers, ":status")

        if end_stream? do
          {status, headers, "", ps, pair}
        else
          {body, ps} = drain_data(sock, ps, stream_id, <<>>)
          {status, headers, body, ps, pair}
        end

      {other, _ps} ->
        flunk("expected response HEADERS on stream #{stream_id}, got: #{inspect(other)}")
    end
  end

  defp drain_data(sock, ps, stream_id, acc) do
    case recv_content_frame(sock, ps) do
      {{:data, ^stream_id, true, data, _flow}, ps} ->
        {acc <> data, ps}

      {{:data, ^stream_id, false, data, _flow}, ps} ->
        drain_data(sock, ps, stream_id, acc <> data)

      {{:headers, ^stream_id, true, true, _block}, ps} ->
        {acc, ps}

      {other, _ps} ->
        flunk("unexpected frame while reading DATA: #{inspect(other)}")
    end
  end

  defp header_value(headers, name) do
    Enum.find_value(headers, fn
      {^name, v} -> v
      _ -> nil
    end)
  end

  defp peer_state, do: %{router: H2FrameRouter.new(), pending: []}

  defp recv_one_frame(_sock, %{pending: [frame | rest]} = ps), do: {frame, %{ps | pending: rest}}

  defp recv_one_frame(sock, %{pending: []} = ps) do
    {:ok, bytes} = :ssl.recv(sock, 0, 5_000)
    {:ok, frames, router} = H2FrameRouter.feed(ps.router, bytes)

    case frames do
      [f | rest] -> {f, %{ps | router: router, pending: rest}}
      [] -> recv_one_frame(sock, %{ps | router: router})
    end
  end

  defp recv_content_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, false, _kw}, ps} ->
        :ok = :ssl.send(sock, encode_frame(0x4, 0x1, 0, <<>>))
        recv_content_frame(sock, ps)

      {{:settings, true, _}, ps} ->
        recv_content_frame(sock, ps)

      {{:window_update, _sid, _incr}, ps} ->
        recv_content_frame(sock, ps)

      {{:ping, false, payload}, ps} ->
        :ok = :ssl.send(sock, encode_frame(0x6, 0x1, 0, payload))
        recv_content_frame(sock, ps)

      {{:ping, true, _}, ps} ->
        recv_content_frame(sock, ps)

      other ->
        other
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end
end
