defmodule AlterneraProxy.Integration.ForwardProxyH2cAuthTest do
  @moduledoc """
  Authentication of h2c prior-knowledge connections on the PLAIN forward
  port.

  The front door authenticates an h2c connection by source IP alone; when no
  proxy user matches, the connection is served with no tenant. Every
  HTTP/1.1 request on the same port without credentials is answered 407, and
  the TLS leg refuses anonymous H2 with GOAWAY(HTTP_1_1_REQUIRED) — see
  `SecureIngressH2cTest`. These cases pin the plain port to the same rule:

    * no identity at all → refused, the origin is never dialed;
    * `proxy-authorization` in the first HEADERS frame → the connection runs
      as that user's tenant (here: H1-only outbound, so the H2→H1 bridge
      serves the HTTP/1.1 origin);
    * wrong credentials → refused, the origin is never dialed.
  """

  # async: false — starts the forward listener (its bound port is a global
  # :persistent_term) and drives the global AuthRateLimiter and ConnectionAdmission ETS.
  use AlterneraProxy.DataCase, async: false

  import Bitwise
  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Proxy.ConnectionAdmission
  alias AlterneraProxy.Proxy.Streaming.H2AlpnCache
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestMatcher

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @empty_settings <<0::24, 0x4::8, 0x0::8, 0::1, 0::31>>
  @http_1_1_required 0x0D
  @enhance_your_calm 0x0B

  setup do
    # H1-only outbound: served as this tenant, an h2c request reaches the
    # HTTP/1.1 origin through the H2→H1 bridge.
    tenant = set_tenant!(create_tenant(), %{allowed_outbound_protocols: [:http1, :https1]})
    proxy_user = create_proxy_user(tenant)
    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      tenant: tenant,
      proxy_user_id: proxy_user.id,
      origin: start_plain_origin!(),
      username: proxy_user.username,
      password: proxy_user.__metadata__[:plaintext_password]
    }
  end

  test "an h2c connection with no identity is refused and never reaches the origin", ctx do
    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, nil)
    result = recv_h2_status(sock)

    assert dials(ctx.origin) == 0,
           "an unauthenticated h2c request must not be forwarded, got: #{inspect(result)}"

    assert result == {:goaway, @http_1_1_required}
    :gen_tcp.close(sock)
  end

  test "credentials in the first HEADERS frame authenticate the connection as their tenant",
       ctx do
    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))

    assert recv_h2_status(sock) == {:ok, "200"},
           "a password-authenticated h2c request must be served under its tenant's settings"

    :gen_tcp.close(sock)
  end

  test "the recorded exchange names the proxy user and the auth method", ctx do
    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))
    assert recv_h2_status(sock) == {:ok, "200"}
    :gen_tcp.close(sock)

    assert_eventually(
      fn ->
        assert [[proxy_user_id, auth_method]] = exchange_auth_rows(ctx.tenant.id)
        assert proxy_user_id == Ecto.UUID.dump!(ctx.proxy_user_id)
        assert auth_method == "basic"
      end,
      timeout: 10_000
    )
  end

  # A preface carries no headers, so a registered source address is all the
  # front door has. The identity it resolves has to reach the codec, as it
  # does on HTTP/1.1 and on the TLS leg; handed none, the codec treated the
  # connection as anonymous and ignored the test-control headers of a proxy
  # user that is opted in to them. Seen from outside: an UPDATE request goes
  # past a matching mock to the origin, so the real response can be recorded.
  test "a connection authenticated by its source address is served as that proxy user", ctx do
    by_address =
      create_proxy_user(ctx.tenant, %{
        auth_methods: [:ip],
        auth_match: :any,
        test_control_headers: true
      })

    create_proxy_ip(by_address, ctx.tenant, "127.0.0.1")
    # The address cache is node-wide: no later test may find this row in it.
    on_exit(&Authenticator.clear_ip_cache/0)

    create_mock!(ctx.tenant, "/mocked")

    # Baseline: the address authenticates, and the mock answers.
    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, nil, path: "/mocked")
    assert recv_h2_status(sock) == {:ok, "200"}
    assert dials(ctx.origin) == 0
    :gen_tcp.close(sock)

    sock = connect!(ctx.port)

    send_h2_request!(sock, ctx.origin.port, nil,
      path: "/mocked",
      extra: [{"alternera-proxy-test-id", "update-me"}, {"alternera-proxy-test-update", "mock"}]
    )

    assert recv_h2_status(sock) == {:ok, "200"}

    assert dials(ctx.origin) == 1,
           "the opted-in proxy user's UPDATE request must reach the origin, not the mock"

    :gen_tcp.close(sock)
  end

  # FWD-5 of docs/PROXY_SECURITY_REVIEW.md: a connection nobody has
  # identified counts against the node's budget of such connections, and
  # stops counting once it has an identity.
  test "a connection counts as unauthenticated until its credentials are accepted", ctx do
    ConnectionAdmission.reset_unauthenticated_counts()
    on_exit(&ConnectionAdmission.reset_unauthenticated_counts/0)

    sock = connect!(ctx.port)

    assert_eventually(fn ->
      assert ConnectionAdmission.unauthenticated_connection_count() == 1
    end)

    send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))
    assert recv_h2_status(sock) == {:ok, "200"}
    assert ConnectionAdmission.unauthenticated_connection_count() == 0

    :gen_tcp.close(sock)
  end

  test "wrong credentials are refused and never reach the origin", ctx do
    before_failures = AuthRateLimiter.get_failure_count("127.0.0.1")

    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, basic(ctx.username, "not-the-password"))
    result = recv_h2_status(sock)

    assert dials(ctx.origin) == 0,
           "a request with wrong credentials must not be forwarded, got: #{inspect(result)}"

    assert result == {:goaway, @http_1_1_required}

    assert AuthRateLimiter.get_failure_count("127.0.0.1") > before_failures,
           "a refused h2c credential must feed the brute-force limiter"

    :gen_tcp.close(sock)
  end

  test "a password-authenticated tenant with a low stream ceiling has it advertised", ctx do
    # The server SETTINGS precede the HEADERS that names the tenant, so they
    # carry the default; the tenant's lower ceiling has to follow.
    set_tenant!(ctx.tenant, %{inbound_http2_max_concurrent_streams: 1})

    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))

    assert {:ok, "200", max_streams} = recv_h2_status_and_max_streams(sock)

    assert List.last(max_streams) == 1,
           "the last MAX_CONCURRENT_STREAMS the client saw must be the tenant's, " <>
             "got #{inspect(max_streams)}"

    :gen_tcp.close(sock)
  end

  test "a password-authenticated connection counts against the tenant quota", ctx do
    set_tenant!(ctx.tenant, %{max_concurrent_connections: 1})
    on_exit(fn -> ConnectionAdmission.reset_tenant_connection_count(ctx.tenant.id) end)

    holder = spawn(fn -> Process.sleep(60_000) end)
    on_exit(fn -> Process.exit(holder, :kill) end)
    assert :ok = ConnectionAdmission.claim_tenant_slot(ctx.tenant.id, holder)

    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))

    assert recv_h2_status(sock) == {:goaway, @enhance_your_calm}
    assert dials(ctx.origin) == 0
    :gen_tcp.close(sock)
  end

  test "a rate-limited source is refused before its credentials are checked", ctx do
    Enum.each(1..25, fn _ -> AuthRateLimiter.record_failure("127.0.0.1") end)
    assert AuthRateLimiter.blocked?("127.0.0.1"), "precondition: the IP is rate limited"

    # Correct credentials: a blocked source must not learn that they are.
    sock = connect!(ctx.port)
    send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))

    assert recv_h2_status(sock) == {:goaway, @http_1_1_required}
    assert dials(ctx.origin) == 0
    :gen_tcp.close(sock)
  end

  # F14 (docs/CONFORMANCE_FINDINGS.md): a cleartext dial has no ALPN, so the
  # h2c preface is the only way to ask. An HTTP/1.1-only origin answers it
  # with a status line; the connector names that (`:h2c_answered_http1`), the
  # codec serves the stream over the H2→H1 bridge, and `H2AlpnCache`
  # remembers the origin so the next request skips the h2c attempt.
  describe "an HTTP/1.1-only origin behind a cleartext URL" do
    setup ctx do
      H2AlpnCache.clear()
      on_exit(&H2AlpnCache.clear/0)
      set_tenant!(ctx.tenant, %{allowed_outbound_protocols: [:http1, :https1, :h2c, :h2]})
      :ok
    end

    test "is served over HTTP/1.1 after one h2c attempt, then remembered", ctx do
      sock = connect!(ctx.port)
      send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))
      assert recv_h2_status(sock) == {:ok, "200"}
      :gen_tcp.close(sock)

      assert dials(ctx.origin) == 2, "the h2c attempt, then the HTTP/1.1 request"

      sock = connect!(ctx.port)
      send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))
      assert recv_h2_status(sock) == {:ok, "200"}
      :gen_tcp.close(sock)

      assert dials(ctx.origin) == 3, "the remembered origin is dialled over HTTP/1.1 only"
    end

    test "is refused by name when the tenant allows no HTTP/1.1 outbound", ctx do
      set_tenant!(ctx.tenant, %{allowed_outbound_protocols: [:h2c, :h2]})

      sock = connect!(ctx.port)
      send_h2_request!(sock, ctx.origin.port, basic(ctx.username, ctx.password))

      assert {"502", body} = recv_h2_answer(sock)

      assert body =~ "(protocol_not_allowed)",
             "the policy names the refusal, not an unreachable upstream: #{inspect(body)}"

      assert dials(ctx.origin) == 1, "the h2c attempt only: HTTP/1.1 is not allowed"
      :gen_tcp.close(sock)
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  defp exchange_auth_rows(tenant_id) do
    {:ok, %{rows: rows}} =
      AlterneraProxy.TrafficRepo.query(
        "SELECT proxy_user_id, auth_method FROM http_exchanges WHERE tenant_id = $1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    rows
  end

  defp basic(username, password), do: "Basic " <> Base.encode64("#{username}:#{password}")

  # A mock that answers every GET of `path` from the proxy.
  defp create_mock!(tenant, path) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "GET #{path}",
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: %{
        "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
        "2" => %{"type" => "path", "pattern" => path, "operator" => "equals", "enabled" => true}
      },
      status_code: 200,
      response_text_body: "served-by-mock",
      response_headers: %{"content-type" => "text/plain"}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  defp connect!(port) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    sock
  end

  defp send_h2_request!(sock, origin_port, proxy_auth, opts \\ []) do
    authority = "127.0.0.1:#{origin_port}"
    path = Keyword.get(opts, :path, "/h2c-auth-#{System.unique_integer([:positive])}")

    headers =
      [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", authority},
        {":path", path},
        {"host", authority}
      ] ++ Keyword.get(opts, :extra, [])

    headers =
      if proxy_auth, do: headers ++ [{"proxy-authorization", proxy_auth}], else: headers

    {:ok, block, _codec} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)
    # END_STREAM ||| END_HEADERS on stream 1.
    frame = encode_frame(0x1, 0x1 ||| 0x4, 1, block)
    :ok = :gen_tcp.send(sock, @preface <> @empty_settings <> frame)
  end

  # `{:ok, status}` for the response, `{:goaway, code}` / `{:rst, code}`
  # for a refusal, `{:error, reason}` when the socket closes or times out.
  defp recv_h2_status(sock) do
    case recv_h2_answer(sock) do
      {status, _body} when is_binary(status) -> {:ok, status}
      other -> other
    end
  end

  # `{status, body}` of stream 1: its HEADERS, then DATA up to END_STREAM;
  # `{:goaway, code}`, `{:rst, code}` or `{:error, reason}` otherwise.
  defp recv_h2_answer(sock), do: await_answer(sock, <<>>, nil, <<>>, deadline())

  defp await_answer(sock, buf, status, body, deadline) do
    case take_frame(buf) do
      {:ok, 0x1, flags, block, rest} ->
        {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)
        status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
        answer_or_more(sock, rest, status, body, flags, deadline)

      {:ok, 0x0, flags, data, rest} ->
        answer_or_more(sock, rest, status, body <> data, flags, deadline)

      {:ok, 0x7, _flags, <<_r::1, _last::31, code::32, _::binary>>, _rest} ->
        {:goaway, code}

      {:ok, 0x3, _flags, <<code::32>>, _rest} ->
        {:rst, code}

      {:ok, _other, _flags, _payload, rest} ->
        await_answer(sock, rest, status, body, deadline)

      :incomplete ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        case :gen_tcp.recv(sock, 0, remaining) do
          {:ok, bytes} -> await_answer(sock, buf <> bytes, status, body, deadline)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # END_STREAM (0x1) on HEADERS or DATA ends the answer.
  defp answer_or_more(_sock, _rest, status, body, flags, _deadline) when (flags &&& 0x1) != 0,
    do: {status, body}

  defp answer_or_more(sock, rest, status, body, _flags, deadline),
    do: await_answer(sock, rest, status, body, deadline)

  # Every SETTINGS_MAX_CONCURRENT_STREAMS value the server sent, in order, up
  # to the response HEADERS.
  defp recv_h2_status_and_max_streams(sock), do: collect_h2(sock, <<>>, [], deadline())

  defp collect_h2(sock, buf, seen, deadline) do
    case take_frame(buf) do
      {:ok, 0x1, _flags, block, _rest} ->
        {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)
        status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
        {:ok, status, Enum.reverse(seen)}

      {:ok, 0x4, _flags, payload, rest} ->
        collect_h2(sock, rest, max_streams_settings(payload) ++ seen, deadline)

      {:ok, 0x7, _flags, <<_r::1, _last::31, code::32, _::binary>>, _rest} ->
        {:goaway, code}

      {:ok, _other, _flags, _payload, rest} ->
        collect_h2(sock, rest, seen, deadline)

      :incomplete ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        case :gen_tcp.recv(sock, 0, remaining) do
          {:ok, bytes} -> collect_h2(sock, buf <> bytes, seen, deadline)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp max_streams_settings(<<0x3::16, value::32, rest::binary>>),
    do: max_streams_settings(rest) ++ [value]

  defp max_streams_settings(<<_id::16, _value::32, rest::binary>>), do: max_streams_settings(rest)
  defp max_streams_settings(<<>>), do: []

  defp take_frame(<<len::24, type::8, flags::8, _r::1, _sid::31, rest::binary>>)
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), tail::binary>> = rest
    {:ok, type, flags, payload, tail}
  end

  defp take_frame(_buf), do: :incomplete

  defp encode_frame(type, flags, stream_id, payload),
    do: <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>

  defp deadline, do: System.monotonic_time(:millisecond) + 10_000

  ## ── cleartext HTTP/1.1 origin that counts every dial ───────────────────

  defp dials(origin), do: :counters.get(origin.dials, 1)

  defp start_plain_origin! do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    dials = :counters.new(1, [])
    spawn(fn -> origin_accept_loop(listener, dials) end)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{port: port, dials: dials}
  end

  defp origin_accept_loop(listener, dials) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        :counters.add(dials, 1, 1)
        handler = spawn(fn -> origin_serve(sock) end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> :ok
          {:error, _} -> :gen_tcp.close(sock)
        end

        origin_accept_loop(listener, dials)

      {:error, _closed} ->
        :ok
    end
  end

  defp origin_serve(sock) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, _head} ->
        body = "h2c-auth-origin"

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
