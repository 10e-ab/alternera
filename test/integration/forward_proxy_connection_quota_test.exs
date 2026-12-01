defmodule AlterneraProxy.Integration.ForwardProxyConnectionQuotaTest do
  @moduledoc """
  The per-tenant connection quota (`max_concurrent_connections`, enforced by
  `ConnectionAdmission.claim_tenant_slot/1`) on the PLAIN forward-proxy port.

  Each case opens one connection that is served and then left open
  (keep-alive H1, or an h2c connection with its stream finished), then opens
  a second one for the same tenant while the first still holds the tenant's
  only slot. The second must be refused, the way the reverse door
  (`ReverseProxyGatingTest`, FR-020) and an over-quota CONNECT
  (`SecureIngressConnectGuardsTest`) already are.

  The CONNECT case is the control: it goes through the parse front door's
  `process_request_with_auth/3`, which claims.
  """

  # async: false — starts the forward listener (its bound port is a global
  # :persistent_term) and asserts on the global ConnectionAdmission and IP-cache ETS.
  use AlterneraProxy.DataCase, async: false

  import Bitwise
  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.ConnectionAdmission
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @empty_settings <<0::24, 0x4::8, 0x0::8, 0::1, 0::31>>
  @enhance_your_calm 0x0B

  setup do
    # H1-only outbound so an h2c client is served through the H2→H1 bridge
    # against the HTTP/1.1 origin below.
    tenant =
      set_tenant!(create_tenant(), %{
        allowed_outbound_protocols: [:http1, :https1],
        max_concurrent_connections: 1
      })

    proxy_user = create_proxy_user(tenant)
    on_exit(fn -> ConnectionAdmission.reset_tenant_connection_count(tenant.id) end)

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      tenant: tenant,
      origin: start_plain_origin!(),
      auth: basic(proxy_user.username, proxy_user.__metadata__[:plaintext_password])
    }
  end

  describe "streaming HTTP/1.1 (absolute-form GET)" do
    test "a second concurrent connection is refused while the first holds the slot", ctx do
      first = connect!(ctx.port)
      assert recv_h1_response(first, h1_get(ctx)) =~ "HTTP/1.1 200"
      slots = slots_in_use(ctx.tenant)

      second = connect!(ctx.port)
      response = recv_h1_response(second, h1_get(ctx))
      assert still_open?(first)

      assert response =~ "HTTP/1.1 503",
             "max_concurrent_connections=1 must refuse a second concurrent " <>
               "forward connection (slots held by the first: #{slots}), got: " <>
               inspect(response)

      assert slots == 1, "the served keep-alive connection must hold a tenant slot"

      :gen_tcp.close(first)
      :gen_tcp.close(second)
    end
  end

  describe "h2c prior knowledge" do
    # IP auth, the shape a plain h2c tenant takes: it is the only identity
    # known when the codec is chosen, so it is what picks the tenant's
    # H1-only outbound. Credentials in the first HEADERS frame resolve the
    # tenant too late for that and the codec dials the origin as h2c.
    setup ctx do
      ip_user = create_proxy_user(ctx.tenant, %{auth_methods: [:ip], auth_match: :any})
      create_proxy_ip(ip_user, ctx.tenant, "127.0.0.1")

      # The IP cache is global ETS that outlives the sandbox rollback.
      on_exit(fn ->
        table = Authenticator.ip_table_name()
        if :ets.whereis(table) != :undefined, do: :ets.delete(table, "127.0.0.1")
      end)

      %{auth: nil}
    end

    test "a second concurrent connection is refused while the first holds the slot", ctx do
      first = connect!(ctx.port)
      send_h2_request!(first, ctx)
      assert {:ok, "200"} = recv_h2_status(first)
      slots = slots_in_use(ctx.tenant)

      second = connect!(ctx.port)
      send_h2_request!(second, ctx)
      result = recv_h2_status(second)
      assert still_open?(first)

      assert result == {:goaway, @enhance_your_calm},
             "max_concurrent_connections=1 must refuse a second concurrent h2c " <>
               "connection with GOAWAY(ENHANCE_YOUR_CALM) (slots held by the first: " <>
               "#{slots}), got: #{inspect(result)}"

      assert slots == 1, "the open h2c connection must hold a tenant slot"

      :gen_tcp.close(first)
      :gen_tcp.close(second)
    end
  end

  describe "WebSocket upgrade" do
    # `WebSocketRelay.relay/3` blocks in the connection's handler process for
    # the whole session, so the slot claimed for the upgrade request is held
    # until the session ends — no hand-off to the relay is needed.
    test "an open session holds the slot; a second connection is refused", ctx do
      {:ok, ws_listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, ws_port} = :inet.port(ws_listener)
      on_exit(fn -> :gen_tcp.close(ws_listener) end)

      first = connect!(ctx.port)
      :ok = :gen_tcp.send(first, ws_upgrade(ctx, ws_port))

      {:ok, upstream} = :gen_tcp.accept(ws_listener, 5_000)
      _head = read_h1(upstream, <<>>, :head_only)

      :ok =
        :gen_tcp.send(
          upstream,
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
            "Connection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
        )

      assert read_h1(first, <<>>, :head_only) =~ "HTTP/1.1 101"
      assert slots_in_use(ctx.tenant) == 1, "the open WebSocket session must hold the slot"

      second = connect!(ctx.port)
      assert recv_h1_response(second, h1_get(ctx)) =~ "HTTP/1.1 503"

      # Ending the session releases the slot.
      :gen_tcp.close(upstream)
      :gen_tcp.close(first)
      assert_eventually(fn -> assert slots_in_use(ctx.tenant) == 0 end)

      :gen_tcp.close(second)
    end
  end

  describe "CONNECT (control)" do
    test "a second concurrent tunnel is refused while the first holds the slot", ctx do
      first = connect!(ctx.port)
      assert recv_h1_response(first, connect_request(ctx), :head_only) =~ "HTTP/1.1 200"
      assert slots_in_use(ctx.tenant) == 1

      second = connect!(ctx.port)
      assert recv_h1_response(second, connect_request(ctx), :head_only) =~ "HTTP/1.1 503"

      :gen_tcp.close(first)
      :gen_tcp.close(second)
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  defp slots_in_use(tenant),
    do: ConnectionAdmission.tenant_connection_stats(tenant.id).current_connections

  # The first connection must still be up when the second is answered, or
  # the case proves nothing about concurrency. Trailing frames (an h2
  # WINDOW_UPDATE, say) are fine; a close is not.
  defp still_open?(sock) do
    case :gen_tcp.recv(sock, 0, 200) do
      {:ok, _bytes} -> true
      {:error, :timeout} -> true
      {:error, _closed} -> false
    end
  end

  defp basic(username, password), do: "Basic " <> Base.encode64("#{username}:#{password}")

  defp connect!(port) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    sock
  end

  defp h1_get(ctx) do
    target = "127.0.0.1:#{ctx.origin.port}"

    "GET http://#{target}/quota-#{System.unique_integer([:positive])} HTTP/1.1\r\n" <>
      "Host: #{target}\r\nProxy-Authorization: #{ctx.auth}\r\n\r\n"
  end

  defp ws_upgrade(ctx, ws_port) do
    target = "127.0.0.1:#{ws_port}"

    "GET http://#{target}/ws HTTP/1.1\r\nHost: #{target}\r\n" <>
      "Upgrade: websocket\r\nConnection: Upgrade\r\n" <>
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n" <>
      "Proxy-Authorization: #{ctx.auth}\r\n\r\n"
  end

  defp connect_request(ctx) do
    target = "127.0.0.1:#{ctx.origin.port}"

    "CONNECT #{target} HTTP/1.1\r\nHost: #{target}\r\n" <>
      "Proxy-Authorization: #{ctx.auth}\r\n\r\n"
  end

  # Sends `request` and reads one response: the head, plus a Content-Length
  # body unless `:head_only` (a CONNECT 200 has no body and keeps the socket).
  defp recv_h1_response(sock, request, mode \\ :full) do
    :ok = :gen_tcp.send(sock, request)
    read_h1(sock, <<>>, mode)
  end

  defp read_h1(sock, buf, mode) do
    if h1_complete?(buf, mode) do
      buf
    else
      case :gen_tcp.recv(sock, 0, 10_000) do
        {:ok, bytes} -> read_h1(sock, buf <> bytes, mode)
        {:error, reason} -> buf <> "<recv #{inspect(reason)}>"
      end
    end
  end

  defp h1_complete?(buf, mode) do
    case :binary.split(buf, "\r\n\r\n") do
      [_incomplete] ->
        false

      [_head, _body] when mode == :head_only ->
        true

      [head, body] ->
        case Regex.run(~r/content-length:\s*(\d+)/i, head) do
          [_, len] -> byte_size(body) >= String.to_integer(len)
          nil -> true
        end
    end
  end

  defp send_h2_request!(sock, ctx) do
    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{ctx.origin.port}"},
      {":path", "/quota-h2c-#{System.unique_integer([:positive])}"},
      {"host", "127.0.0.1:#{ctx.origin.port}"}
    ]

    headers = if ctx.auth, do: headers ++ [{"proxy-authorization", ctx.auth}], else: headers

    {:ok, block, _codec} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)
    # END_STREAM ||| END_HEADERS on stream 1.
    frame = encode_frame(0x1, 0x1 ||| 0x4, 1, block)
    :ok = :gen_tcp.send(sock, @preface <> @empty_settings <> frame)
  end

  # `{:ok, status}` for a HEADERS frame, `{:goaway, code}` / `{:rst, code}`
  # for a refusal, `{:error, reason}` when the socket closes or times out.
  defp recv_h2_status(sock), do: await_h2(sock, <<>>, deadline())

  defp await_h2(sock, buf, deadline) do
    case take_frame(buf) do
      {:ok, 0x1, block, _rest} ->
        {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)
        {:ok, Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)}

      {:ok, 0x7, <<_r::1, _last::31, code::32, _::binary>>, _rest} ->
        {:goaway, code}

      {:ok, 0x3, <<code::32>>, _rest} ->
        {:rst, code}

      {:ok, _other, _payload, rest} ->
        await_h2(sock, rest, deadline)

      :incomplete ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        case :gen_tcp.recv(sock, 0, remaining) do
          {:ok, bytes} -> await_h2(sock, buf <> bytes, deadline)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp take_frame(<<len::24, type::8, _flags::8, _r::1, _sid::31, rest::binary>>)
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), tail::binary>> = rest
    {:ok, type, payload, tail}
  end

  defp take_frame(_buf), do: :incomplete

  defp encode_frame(type, flags, stream_id, payload),
    do: <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>

  defp deadline, do: System.monotonic_time(:millisecond) + 10_000

  ## ── cleartext origin: one response per upstream connection ─────────────

  defp start_plain_origin! do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    spawn(fn -> origin_accept_loop(listener) end)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{port: port}
  end

  defp origin_accept_loop(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        handler = spawn(fn -> origin_serve(sock) end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> :ok
          {:error, _} -> :gen_tcp.close(sock)
        end

        origin_accept_loop(listener)

      {:error, _closed} ->
        :ok
    end
  end

  defp origin_serve(sock) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, _head} ->
        body = "quota-origin"

        _ =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <> body
          )

        :gen_tcp.close(sock)

      {:error, _} ->
        :gen_tcp.close(sock)
    end
  end
end
