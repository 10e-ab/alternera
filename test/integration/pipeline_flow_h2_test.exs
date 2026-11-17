defmodule AlterneraProxy.Integration.PipelineFlowH2Test do
  @moduledoc """
  The flow at the HTTP/2 reverse door (spec 056 S1, `contracts/the-flow.md`
  cases 1, 2 and 14). The twin of `PipelineFlowH1Test`: pipelines A (10),
  B (40) and C (100) append their letter to the request header `x-order`
  on the request side and to the response header `x-back` on the response
  side.

  The frame helpers are the ones `ReverseProxyH2Test` uses.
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

  defp append_request(letter),
    do: %{
      "id" => "order-#{String.downcase(letter)}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return (req.headers["x-order"] or "") .. "#{letter}"|,
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "request_headers", "name" => "x-order"}}
        ]
      }
    }

  defp append_response(letter),
    do: %{
      "id" => "back-#{String.downcase(letter)}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return (res.headers["x-back"] or "") .. "#{letter}"|,
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "x-back"}}
        ]
      }
    }

  defp continue, do: %{"id" => "next", "type" => "continue"}

  defp onion(letter),
    do: [append_request(letter), continue(), append_response(String.downcase(letter))]

  defp add(ctx, name, priority, prefix, flow) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: name,
      host_pattern: ctx.host,
      enabled: true,
      priority: priority,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => prefix}],
      flow: flow
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  setup do
    tenant = RP.create_reverse_tenant!(%{name: "Flow H2 #{System.unique_integer([:positive])}"})
    host = RP.unique_hostname("flow-h2")
    upstream = RP.start_upstream!(body: "upstream-ok")
    {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

    RP.create_reverse_site!(tenant,
      hostnames: [host],
      upstream_port: upstream.port,
      server_certificate_id: cert.id
    )

    %{tls_port: tls_port} = RP.start_reverse_listeners!()

    %{tenant: tenant, host: host, upstream: upstream, tls_port: tls_port}
  end

  test "case 1: request sides A,B,C, response sides C,B,A", ctx do
    add(ctx, "A", 10, "/one", onion("A"))
    add(ctx, "B", 40, "/one", onion("B"))
    add(ctx, "C", 100, "/one", onion("C"))

    {status, headers, body} = h2_get(ctx.tls_port, ctx.host, "/one")

    assert status == "200"
    assert body == "upstream-ok"
    assert header_value(headers, "x-back") == "cba"
    assert received_header(ctx.upstream, "x-order") == "ABC"
  end

  test "case 2: a pivotless C answers, the upstream is not dialed", ctx do
    add(ctx, "A", 10, "/two", onion("A"))

    add(ctx, "C", 100, "/two", [
      %{
        "id" => "make",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => ~s|return "from C"|}
      }
    ])

    {status, headers, body} = h2_get(ctx.tls_port, ctx.host, "/two")

    assert status == "200"
    assert body == "from C"
    assert header_value(headers, "x-back") == "a"
    assert RP.upstream_connection_count(ctx.upstream) == 0
  end

  test "case 15: on a site that lost its upstream, an Upstream step fails no_upstream; a Continue gets the 404",
       ctx do
    host = RP.unique_hostname("lost-h2")
    {cert, _fixture} = RP.create_server_certificate!(ctx.tenant, hostname: host)

    site =
      RP.create_reverse_site!(ctx.tenant,
        hostnames: [host],
        upstream_port: 1,
        server_certificate_id: cert.id
      )

    # Saved while the site had an upstream; the site loses it afterwards.
    lost = fn name, prefix, flow ->
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: name,
        host_pattern: host,
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => prefix}],
        flow: flow,
        on_error: [
          %{
            "id" => "handles",
            "plugin" => "respond",
            "settings" => %{"status" => 502, "body" => "${error.type}"}
          }
        ]
      })
    end

    lost.("up", "/up", [%{"id" => "up", "type" => "upstream"}])
    lost.("cont", "/cont", [continue()])

    site
    |> Ash.Changeset.for_update(:update, %{
      upstream_scheme: nil,
      upstream_host: nil,
      upstream_port: nil
    })
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    Pipelines.Engine.clear_cache(ctx.tenant.id)

    assert {"502", _headers, "no_upstream"} = h2_get(ctx.tls_port, host, "/up")
    assert {"404", _headers, "Not Found"} = h2_get(ctx.tls_port, host, "/cont")
  end

  test "case 16: a pivotless C's answer waits for A's request check, on a GET with no body",
       ctx do
    user = AlterneraProxy.TestHelpers.create_user(%{current_tenant_id: ctx.tenant.id})

    {:ok, _definition} =
      Pipelines.ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Orders",
          namespace: "orders",
          hosts: [ctx.host],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Orders", "version" => "1"},
            "paths" => %{
              "/sixteen/orders" => %{
                "get" => %{"responses" => %{"200" => %{"description" => "the orders"}}}
              }
            }
          }
        },
        actor: user,
        tenant: ctx.tenant.id
      )

    add(ctx, "A", 10, "/sixteen", [
      %{
        "id" => "check-request",
        "plugin" => "validate_api",
        "settings" => %{"api_definition" => "Orders"}
      },
      continue()
    ])

    add(ctx, "C", 100, "/sixteen", [
      %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "from C", "content_type" => "text/plain"}
      }
    ])

    assert {"404", _headers, _body} = h2_get(ctx.tls_port, ctx.host, "/sixteen/missing")
    assert {"200", _headers, "from C"} = h2_get(ctx.tls_port, ctx.host, "/sixteen/orders")
    assert RP.upstream_connection_count(ctx.upstream) == 0
  end

  test "case 14: two streams on one connection, an answer and a forward", ctx do
    add(ctx, "C", 100, "/answered", [
      %{
        "id" => "make",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => ~s|return "made"|}
      }
    ])

    add(ctx, "U", 100, "/forwarded", [%{"id" => "upstream", "type" => "upstream"}])

    {sock, ps} = h2_connect(ctx.tls_port, ctx.host)
    pair = H2HpackCodecPair.new(4096, 4096)

    pair = send_request(sock, pair, 1, request_headers(ctx.host, "/answered"))
    {status1, _h1, body1, ps, pair} = read_response(sock, ps, pair, 1)

    pair = send_request(sock, pair, 3, request_headers(ctx.host, "/forwarded"))
    {status3, _h3, body3, _ps, _pair} = read_response(sock, ps, pair, 3)

    :ssl.close(sock)

    assert {status1, body1} == {"200", "made"}
    assert {status3, body3} == {"200", "upstream-ok"}
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp received_header(upstream, name) do
    [raw | _] = upstream |> RP.upstream_requests() |> Enum.reverse()

    raw
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [header, value] -> if String.downcase(header) == name, do: String.trim(value)
        _ -> nil
      end
    end)
  end

  defp request_headers(host, path),
    do: [{":method", "GET"}, {":scheme", "https"}, {":authority", host}, {":path", path}]

  defp h2_get(tls_port, host, path) do
    {sock, ps} = h2_connect(tls_port, host)
    pair = H2HpackCodecPair.new(4096, 4096)
    pair = send_request(sock, pair, 1, request_headers(host, path))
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
