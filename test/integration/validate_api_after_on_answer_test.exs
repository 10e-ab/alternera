defmodule AlterneraProxy.Integration.ValidateApiAfterOnAnswerTest do
  @moduledoc """
  A Validate API definition step alone in After, on the answer of an
  Implementation of own steps (a Respond), at both reverse doors. The
  answer's body does not fit the definition, so the step fails it with
  502, as it does an upstream's answer.

  An answer a Request step makes, its body written whole to the response
  body, carries the service's Content-Type, so the check takes it
  (Alternera Store F49: it went out with none, and the check refused it).

  With a request body check in Before, the answer is made in the request
  body phase, and its stop stayed on the exchange the response steps ran
  on. After holds no head step, so the response head phase, which clears
  it, did not run, and `MockResponseSteps.apply/4` read the stale stop as
  a head step that answered: the check was skipped and the bad answer went
  out with 200 (Alternera Store F47). With a Set beside the check the head
  phase ran and the check ran.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Bitwise
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Proxy.Streaming.H2FrameRouter
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP
  alias AlterneraProxy.TestHelpers

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # The price is a string; the answer below gives a number.
  @responses %{
    "200" => %{
      "description" => "the price",
      "content" => %{
        "application/json" => %{
          "schema" => %{
            "type" => "object",
            "required" => ["price"],
            "properties" => %{"price" => %{"type" => "string"}}
          }
        }
      }
    }
  }

  @paths %{
    "/price" => %{
      "get" => %{"responses" => @responses},
      "post" => %{
        "requestBody" => %{
          "required" => true,
          "content" => %{
            "application/json" => %{
              "schema" => %{
                "type" => "object",
                "required" => ["sku"],
                "properties" => %{"sku" => %{"type" => "string"}}
              }
            }
          }
        },
        "responses" => @responses
      }
    }
  }

  # The service a Request step calls: a price that fits, as JSON.
  defmodule PriceCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(_call, _opts) do
      {:ok,
       %{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: ~s({"price":"12.50"}),
         exchange_id: "price-call"
       }}
    end
  end

  setup do
    listeners = RP.start_reverse_listeners!()
    tenant = RP.create_reverse_tenant!()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    host = RP.unique_hostname("after-on-answer")
    upstream = RP.start_upstream!(body: "upstream-ok")
    {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

    RP.create_reverse_site!(tenant,
      hostnames: [host],
      upstream_port: upstream.port,
      server_certificate_id: cert.id
    )

    {:ok, _definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Prices",
          namespace: "prices",
          hosts: [host],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Prices", "version" => "1"},
            "paths" => @paths
          }
        },
        actor: user,
        tenant: tenant.id
      )

    %{
      http_port: listeners.http_port,
      tls_port: listeners.tls_port,
      tenant: tenant,
      host: host
    }
  end

  defp price_pipeline(ctx, price, after_steps, before \\ []) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "Price",
      host_pattern: ctx.host,
      enabled: true,
      priority: 100,
      conditions: [],
      before: before,
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{
            "status" => 200,
            "content_type" => "application/json",
            "body" => ~s({"price":#{price}})
          }
        }
      ],
      after: after_steps
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  # The Implementation is a Request step whose body is the answer's, the
  # request body sent on when there is one (the Store's carrier call).
  defp request_pipeline(ctx, before) do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, PriceCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    user = TestHelpers.create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})
    source = if before == [], do: %{}, else: %{"source" => %{"in" => "request_body"}}

    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "Price",
      host_pattern: ctx.host,
      enabled: true,
      priority: 100,
      conditions: [],
      before: before,
      implementation: [
        %{
          "id" => "price",
          "plugin" => "request",
          "settings" =>
            Map.merge(source, %{
              "method" => "POST",
              "url" => "https://prices.example/price",
              "proxy_user_id" => user.id,
              "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
            })
        }
      ],
      after: [check_response()]
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  defp check_response,
    do: %{
      "id" => "check-response",
      "plugin" => "validate_api",
      "settings" => %{"api_definition" => "Prices"}
    }

  defp check_request,
    do: %{
      "id" => "check-request",
      "plugin" => "validate_api",
      "settings" => %{"api_definition" => "Prices"}
    }

  defp mark,
    do: %{
      "id" => "mark",
      "plugin" => "set",
      "settings" => %{
        "values" => [%{"to" => %{"in" => "response_headers", "name" => "x-mark"}, "value" => "1"}]
      }
    }

  defp h1_get(ctx) do
    assert {:ok, response} = RP.h1_request(ctx.http_port, "GET", "/price", [{"Host", ctx.host}])
    response
  end

  defp h1_post(ctx) do
    assert {:ok, response} =
             RP.h1_request(
               ctx.http_port,
               "POST",
               "/price",
               [{"Host", ctx.host}, {"Content-Type", "application/json"}],
               body: ~s({"sku":"A-1"})
             )

    response
  end

  describe "HTTP/1.1, an answer made after a request body check" do
    test "a body check alone in After fails an answer that does not fit", ctx do
      price_pipeline(ctx, "12.5", [check_response()], [check_request()])
      assert h1_post(ctx).status == 502
    end

    test "with a head step beside it the check fails it too", ctx do
      price_pipeline(ctx, "12.5", [check_response(), mark()], [check_request()])
      assert h1_post(ctx).status == 502
    end

    test "an answer that fits goes through", ctx do
      price_pipeline(ctx, ~s("12.50"), [check_response()], [check_request()])
      response = h1_post(ctx)
      assert response.status == 200
      assert response.body == ~s({"price":"12.50"})
    end
  end

  describe "HTTP/1.1" do
    test "a body check alone in After fails an answer that does not fit", ctx do
      price_pipeline(ctx, "12.5", [check_response()])
      assert h1_get(ctx).status == 502
    end

    test "with a head step beside it the check fails it too", ctx do
      price_pipeline(ctx, "12.5", [check_response(), mark()])
      assert h1_get(ctx).status == 502
    end

    test "an answer that fits goes through", ctx do
      price_pipeline(ctx, ~s("12.50"), [check_response()])
      response = h1_get(ctx)
      assert response.status == 200
      assert response.body == ~s({"price":"12.50"})
    end
  end

  describe "HTTP/2, an answer made after a request body check" do
    test "a body check alone in After fails an answer that does not fit", ctx do
      price_pipeline(ctx, "12.5", [check_response()], [check_request()])
      {status, _headers, _body} = h2_post(ctx.tls_port, ctx.host, "/price", ~s({"sku":"A-1"}))
      assert status == "502"
    end

    test "an answer that fits goes through", ctx do
      price_pipeline(ctx, ~s("12.50"), [check_response()], [check_request()])
      {status, _headers, body} = h2_post(ctx.tls_port, ctx.host, "/price", ~s({"sku":"A-1"}))
      assert status == "200"
      assert body == ~s({"price":"12.50"})
    end
  end

  describe "HTTP/2" do
    test "a body check alone in After fails an answer that does not fit", ctx do
      price_pipeline(ctx, "12.5", [check_response()])
      {status, _headers, _body} = h2_get(ctx.tls_port, ctx.host, "/price")
      assert status == "502"
    end

    test "an answer that fits goes through", ctx do
      price_pipeline(ctx, ~s("12.50"), [check_response()])
      {status, _headers, body} = h2_get(ctx.tls_port, ctx.host, "/price")
      assert status == "200"
      assert body == ~s({"price":"12.50"})
    end
  end

  describe "an answer a Request step makes (F49)" do
    test "HTTP/1.1: carries the service's Content-Type, and the check takes it", ctx do
      request_pipeline(ctx, [])
      response = h1_get(ctx)
      assert response.status == 200
      assert response.body == ~s({"price":"12.50"})
      assert RP.header_value(response.headers, "content-type") =~ "application/json"
    end

    test "HTTP/1.1, after a request body check: the same", ctx do
      request_pipeline(ctx, [check_request()])
      response = h1_post(ctx)
      assert response.status == 200
      assert RP.header_value(response.headers, "content-type") =~ "application/json"
    end

    test "HTTP/2: the same", ctx do
      request_pipeline(ctx, [])
      {status, headers, body} = h2_get(ctx.tls_port, ctx.host, "/price")
      assert status == "200"
      assert body == ~s({"price":"12.50"})
      assert header_value(headers, "content-type") =~ "application/json"
    end
  end

  # The frame helpers are `PipelineFlowH2Test`'s.

  defp h2_get(tls_port, host, path) do
    {sock, ps} = h2_connect(tls_port, host)
    pair = H2HpackCodecPair.new(4096, 4096)

    headers = [
      {":method", "GET"},
      {":scheme", "https"},
      {":authority", host},
      {":path", path}
    ]

    {:ok, block, pair} = H2HpackCodecPair.encode(pair, headers)
    :ok = :ssl.send(sock, encode_frame(0x1, 0x1 ||| 0x4, 1, block))
    {status, headers, body, _ps, _pair} = read_response(sock, ps, pair, 1)
    :ssl.close(sock)
    {status, headers, body}
  end

  defp h2_post(tls_port, host, path, body) do
    {sock, ps} = h2_connect(tls_port, host)
    pair = H2HpackCodecPair.new(4096, 4096)

    headers = [
      {":method", "POST"},
      {":scheme", "https"},
      {":authority", host},
      {":path", path},
      {"content-type", "application/json"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    {:ok, block, pair} = H2HpackCodecPair.encode(pair, headers)
    :ok = :ssl.send(sock, encode_frame(0x1, 0x4, 1, block) <> encode_frame(0x0, 0x1, 1, body))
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
