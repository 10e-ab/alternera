defmodule ReactiveProxy.Integration.SecureIngressSchemeTest do
  @moduledoc """
  T011 — upstream scheme rule + recording invariants for the secure forward
  proxy, per `specs/029-secure-forward-proxy/contracts/listener_behavior.md`
  §3 (scheme rule, CONNECT inside the TLS leg) and §5 (recording invariants).

  Scheme rule (research R6): the upstream scheme derives from the request
  form / CONNECT, NOT from the proxy-leg socket being `:sslsocket` — a
  TLS-to-proxy connection carrying `GET http://…` absolute-form must dial the
  upstream with PLAIN HTTP.

  TDD (RED, Phase 3.2): written BEFORE `SSL.ProxyClientCertificate`,
  `SSL.ProxyClientCertStore`, the TLS accept path and the
  `tls_to_proxy`/`client_cert_fingerprint` columns exist. Setup fails at
  runtime on the missing Ash resource; recording queries against the missing
  columns error and are treated as "no rows yet" (clean assert_eventually
  timeout) — both are the expected failing states.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo (reverse_proxy_recording_test.exs precedent).
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.SecureIngressTestHelpers
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.SSL.ProxyClientCertStore
  alias ReactiveProxy.Test.MtlsFixtures
  alias ReactiveProxy.TrafficRepo

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    upstream = start_plain_upstream!("scheme-upstream-ok")

    tenant = create_tenant()
    # :client_cert among the methods or the store excludes the registration
    # from handshake matching (unified auth model, Phase 3.5b amendment).
    proxy_user =
      create_proxy_user(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

    password = proxy_user.__metadata__[:plaintext_password]

    registration = register_cert!(tenant, proxy_user)
    refresh_cert_store!()

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      upstream: upstream,
      tenant: tenant,
      proxy_user: proxy_user,
      password: password,
      registration: registration
    }
  end

  describe "upstream scheme rule (LB §3, research R6)" do
    test "TLS-to-proxy + absolute-form http:// dials the upstream with PLAIN HTTP", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp = request!(sock, absolute_get(ctx.upstream.port, "/scheme-plain"))

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "the request must be proxied to the plain upstream, got: #{inspect(resp)}"

      assert resp =~ ctx.upstream.body

      # The upstream must have received a parseable PLAIN-HTTP request line —
      # had the proxy dialed it with TLS (the `tls_inbound?/1` hazard), the
      # upstream would only ever see an unparseable ClientHello and no head
      # would be captured.
      heads = ctx.upstream.heads.()

      assert Enum.any?(heads, &String.starts_with?(&1, "GET /scheme-plain HTTP/1.1")),
             "the upstream must receive a plain-HTTP GET, got heads: #{inspect(heads)}"

      :ssl.close(sock)
    end

    test "the RECORDED url keeps the http:// scheme it was dialed with", ctx do
      # The dial half above was always right; the recording half was not.
      # `original_scheme` was derived from the inbound transport alone, so an
      # absolute-form `http://` request arriving over the TLS leg was stored
      # as `https://host:80/...` — scheme and port contradicting each other,
      # and the monitor overstating an upstream hop that ran in cleartext.
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      path = "/scheme-recorded-#{System.unique_integer([:positive])}"
      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      assert_eventually(
        fn ->
          rows = exchange_rows(ctx.tenant.id, path, "url")
          assert [[url] | _] = rows, "expected a recorded http_exchange for #{path}"

          assert String.starts_with?(url, "http://"),
                 "a cleartext upstream must be recorded as http:// even though the " <>
                   "client reached the proxy over TLS, got: #{inspect(url)}"

          refute String.starts_with?(url, "https://"),
                 "the proxy leg's TLS must not leak into the recorded upstream scheme"
        end,
        timeout: 10_000
      )
    end

    test "CONNECT inside the TLS leg tunnels on the cert pre_auth without credentials", ctx do
      tls_upstream = MtlsFixtures.mtls_server(client_auth: :none)
      on_exit(fn -> tls_upstream.stop.() end)

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      :ok =
        :ssl.send(
          sock,
          "CONNECT 127.0.0.1:#{tls_upstream.port} HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{tls_upstream.port}\r\n\r\n"
        )

      assert {:ok, resp} = recv_response(sock)

      refute resp =~ "HTTP/1.1 407",
             "the tunnel must reuse the cert pre_auth — no Proxy-Authorization " <>
               "needed (LB §3), got: #{inspect(resp)}"

      assert resp =~ "HTTP/1.1 200",
             "CONNECT over an established cert connection must be granted, got: #{inspect(resp)}"

      # NOTE: nested `:ssl.connect` over an already-established sslsocket
      # (TLS-in-TLS) is not supported by OTP's upgrade API, so the inner
      # handshake is not driven here — the credential-less CONNECT 200 is the
      # contract assertion. The inner-leg mechanics are covered by the existing
      # CONNECT/MITM suites once the TLS front door dispatches into them.
      # Byte-level relay through the established tunnel (both directions) is
      # covered by the mixed-transport relay test below.
      :ssl.close(sock)
    end

    test "bytes relay BOTH directions through a TLS-leg CONNECT tunnel", ctx do
      # Regression: `unified_tunnel_loop/5` hardcoded `:gen_tcp.send` in its
      # `{:tcp, upstream, data}` clause, so the first upstream byte crashed
      # the handler when the client leg is an `:sslsocket` (mixed-transport
      # tunnel). The payload here is arbitrary bytes, not TLS — the relay is
      # transport-agnostic and the crash was direction-specific.
      echo = start_tcp_echo_upstream!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      :ok =
        :ssl.send(
          sock,
          "CONNECT 127.0.0.1:#{echo.port} HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{echo.port}\r\n\r\n"
        )

      assert {:ok, resp} = recv_response(sock)
      assert resp =~ "HTTP/1.1 200", "CONNECT must be granted, got: #{inspect(resp)}"

      # Two round trips: the first proves both directions work at all; the
      # second proves the tunnel SURVIVES the first upstream->client write
      # (the original crash tore the connection down at exactly that point).
      for n <- 1..2 do
        payload = "PING-#{n}-#{System.unique_integer([:positive])}"
        :ok = :ssl.send(sock, payload)

        expected = "ECHO:" <> payload

        assert {:ok, ^expected} = recv_tunnel_bytes(sock, byte_size(expected)),
               "round trip #{n}: the upstream's reply must reach the TLS client"
      end

      :ssl.close(sock)
    end
  end

  describe "recording invariants (LB §5)" do
    test "a cert-authed connection yields an inbound_connections row with TLS + cert metadata",
         ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp = request!(sock, absolute_get(ctx.upstream.port, "/cert-recorded"))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      fx = MtlsFixtures.fixtures()

      inbound_id =
        assert_eventually(
          fn ->
            rows = exchange_rows(ctx.tenant.id, "/cert-recorded", "inbound_connection_id")

            assert [[id] | _] = rows, "expected a recorded http_exchange for /cert-recorded"
            assert id != nil, "the exchange must reference its inbound connection"
            id
          end,
          timeout: 10_000
        )

      assert_eventually(
        fn ->
          rows =
            traffic_query(
              "SELECT tls_to_proxy, client_cert_fingerprint, auth_method, alpn_protocol, " <>
                "tls_version, handshake_duration_us, proxy_user_id " <>
                "FROM inbound_connections WHERE id = $1",
              [inbound_id]
            )

          assert [[tls_to_proxy, fingerprint, auth_method, alpn, tls_version, hs_us, pu_id]] =
                   rows,
                 "expected the inbound_connections row referenced by the exchange " <>
                   "(with the 029 columns present)"

          assert tls_to_proxy == true,
                 "proxy-leg TLS must be recorded as tls_to_proxy: true"

          assert fingerprint == fx.client.fingerprint_sha256,
                 "client_cert_fingerprint must be the registered leaf's sha256"

          assert auth_method == "cert"
          assert alpn == "http/1.1"
          assert tls_version != nil, "tls_version must be recorded"
          assert is_integer(hs_us) and hs_us > 0, "handshake_duration_us must be recorded"
          assert Ecto.UUID.load!(pu_id) == ctx.proxy_user.id
        end,
        timeout: 10_000
      )
    end

    test "an auth_match :all connection is attributed only once the password extra is satisfied",
         ctx do
      # The row is opened at handshake time, but under :all with :password
      # the certificate alone has NOT authenticated the connection — the
      # credentials are still owed on the first request head. An audit row
      # must never claim an authentication that never happened, and once it
      # does happen it must record the COMBINATION (contract §5), not "cert".
      ctx.proxy_user
      |> Ash.Changeset.for_update(:update, %{
        auth_methods: [:password, :client_cert],
        auth_match: :all
      })
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      :ok = ProxyClientCertStore.refresh()

      fx = MtlsFixtures.fixtures()

      # 1. cert only → 407, so the row must stay unattributed.
      assert {:ok, refused} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp = request!(refused, absolute_get(ctx.upstream.port, "/all-refused", [], "close"))
      assert resp =~ "HTTP/1.1 407"
      :ssl.close(refused)

      assert_eventually(
        fn ->
          # Scoped to THIS test's tenant: the fixture certificate is shared
          # across the secure-ingress files, so an unscoped fingerprint query
          # also matches connections other files opened.
          rows =
            traffic_query(
              "SELECT auth_method, proxy_user_id FROM inbound_connections " <>
                "WHERE client_cert_fingerprint = $1 AND tenant_id = $2",
              [fx.client.fingerprint_sha256, Ecto.UUID.dump!(ctx.tenant.id)]
            )

          assert [[auth_method, pu_id]] = rows,
                 "expected exactly the refused connection's row so far"

          assert auth_method == nil,
                 "a connection that 407'd must not claim it authenticated, got: #{inspect(auth_method)}"

          assert pu_id == nil,
                 "a connection that 407'd must not be attributed to a proxy user"
        end,
        timeout: 10_000
      )

      # 2. cert + same-user credentials → 200, and now the row is stamped.
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock,
          absolute_get(
            ctx.upstream.port,
            "/all-satisfied",
            [basic_auth_header(ctx.proxy_user.username, ctx.password)],
            "close"
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      assert_eventually(
        fn ->
          rows =
            traffic_query(
              "SELECT auth_method, proxy_user_id FROM inbound_connections " <>
                "WHERE client_cert_fingerprint = $1 AND tenant_id = $2 " <>
                "AND auth_method IS NOT NULL",
              [fx.client.fingerprint_sha256, Ecto.UUID.dump!(ctx.tenant.id)]
            )

          assert [[auth_method, pu_id]] = rows,
                 "expected the authenticated connection's row to be stamped"

          assert auth_method == "cert+basic",
                 "the recorded method must be the passing combination, got: #{inspect(auth_method)}"

          assert Ecto.UUID.load!(pu_id) == ctx.proxy_user.id
        end,
        timeout: 10_000
      )
    end

    test "a no-cert TLS connection records its row once in-tunnel auth names the tenant", ctx do
      # Regression: the row used to be inserted at handshake with a nil
      # tenant_id — rejected by the table's NOT NULL constraint, record
      # silently lost ("[ConnectionRecorder] … permanently rejected").
      # The insert is now DEFERRED until per-request auth names the tenant
      # (plain-leg parity), carrying the handshake-time TLS facts with it.
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

      resp =
        request!(
          sock,
          absolute_get(
            ctx.upstream.port,
            "/nocert-recorded",
            [basic_auth_header(ctx.proxy_user.username, ctx.password)]
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      inbound_id =
        assert_eventually(
          fn ->
            rows = exchange_rows(ctx.tenant.id, "/nocert-recorded", "inbound_connection_id")

            assert [[id] | _] = rows, "expected a recorded http_exchange for /nocert-recorded"
            assert id != nil, "the exchange must reference its inbound connection"
            id
          end,
          timeout: 10_000
        )

      assert_eventually(
        fn ->
          rows =
            traffic_query(
              "SELECT tls_to_proxy, client_cert_fingerprint, auth_method, alpn_protocol, " <>
                "tls_version, handshake_duration_us, proxy_user_id, tenant_id " <>
                "FROM inbound_connections WHERE id = $1",
              [inbound_id]
            )

          assert [[tls_to_proxy, fingerprint, auth_method, alpn, tls_version, hs_us, pu_id, t_id]] =
                   rows,
                 "the deferred inbound row must be inserted once auth succeeds"

          assert tls_to_proxy == true
          assert fingerprint == nil, "no cert was presented"
          assert auth_method == "basic"
          assert alpn == "http/1.1", "handshake-time TLS facts must survive the deferral"
          assert tls_version != nil
          assert is_integer(hs_us) and hs_us > 0
          assert Ecto.UUID.load!(pu_id) == ctx.proxy_user.id
          assert Ecto.UUID.load!(t_id) == ctx.tenant.id
        end,
        timeout: 10_000
      )
    end

    test "a no-cert TLS CONNECT records its row once the CONNECT's credentials pass", ctx do
      # Same deferral, CONNECT flavor: SecureIngress.handle_connect_over_tls
      # materializes the pending row after authorize_connect names the tenant.
      echo = start_tcp_echo_upstream!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

      :ok =
        :ssl.send(
          sock,
          "CONNECT 127.0.0.1:#{echo.port} HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{echo.port}\r\n" <>
            basic_auth_header(ctx.proxy_user.username, ctx.password) <> "\r\n\r\n"
        )

      assert {:ok, resp} = recv_response(sock)
      assert resp =~ "HTTP/1.1 200", "credentialed CONNECT must be granted, got: #{inspect(resp)}"
      :ssl.close(sock)

      assert_eventually(
        fn ->
          rows =
            traffic_query(
              "SELECT tls_to_proxy, auth_method, proxy_user_id FROM inbound_connections " <>
                "WHERE tenant_id = $1 AND tls_to_proxy = true",
              [Ecto.UUID.dump!(ctx.tenant.id)]
            )

          assert [[true, auth_method, pu_id]] = rows,
                 "expected exactly the CONNECT connection's row for this tenant"

          assert auth_method == "basic"
          assert Ecto.UUID.load!(pu_id) == ctx.proxy_user.id
        end,
        timeout: 10_000
      )
    end

    test "a plain connection's row never claims tls_to_proxy", ctx do
      resp =
        proxy_plain_request(
          ctx.port,
          absolute_get(
            ctx.upstream.port,
            "/plain-recorded",
            [basic_auth_header(ctx.proxy_user.username, ctx.password)]
          )
        )

      assert resp =~ "HTTP/1.1 200"
      assert resp =~ ctx.upstream.body

      inbound_id =
        assert_eventually(
          fn ->
            rows = exchange_rows(ctx.tenant.id, "/plain-recorded", "inbound_connection_id")

            assert [[id] | _] = rows, "expected a recorded http_exchange for /plain-recorded"
            assert id != nil, "the exchange must reference its inbound connection"
            id
          end,
          timeout: 10_000
        )

      assert_eventually(
        fn ->
          rows =
            traffic_query(
              "SELECT tls_to_proxy FROM inbound_connections WHERE id = $1",
              [inbound_id]
            )

          assert [[tls_to_proxy]] = rows,
                 "expected the inbound_connections row (with the tls_to_proxy column present)"

          refute tls_to_proxy == true,
                 "a plain connection must not be recorded as TLS-to-proxy (LB §5)"
        end,
        timeout: 10_000
      )
    end
  end

  # ── registration / store helpers (RED: modules do not exist yet) ─────────

  defp register_cert!(tenant, proxy_user) do
    ReactiveProxy.SSL.ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, %{
      name: "access cert #{System.unique_integer([:positive])}",
      cert_pem: MtlsFixtures.fixtures().client.cert_pem,
      proxy_user_id: proxy_user.id
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp refresh_cert_store! do
    :ok = ProxyClientCertStore.refresh()
  end

  # ── recording query helpers (reverse_proxy_recording_test.exs technique) ─

  defp exchange_rows(tenant_id, url_fragment, cols) do
    traffic_query(
      "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
      [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment <> "%"]
    )
  end

  defp traffic_query(sql, params) do
    case TrafficRepo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        rows

      {:error, _} ->
        # Treat query errors (e.g. `tls_to_proxy`/`client_cert_fingerprint`
        # before their migration lands) as "no rows yet" so assert_eventually
        # reports a clean failure.
        []
    end
  end

  # ── raw HTTP clients ─────────────────────────────────────────────────────

  defp absolute_get(upstream_port, path, extra_headers \\ [], connection \\ "close") do
    headers =
      ["Host: 127.0.0.1:#{upstream_port}" | extra_headers] ++ ["Connection: #{connection}"]

    "GET http://127.0.0.1:#{upstream_port}#{path} HTTP/1.1\r\n" <>
      Enum.map_join(headers, "\r\n", & &1) <> "\r\n\r\n"
  end

  defp basic_auth_header(username, password) do
    "Proxy-Authorization: Basic " <> Base.encode64("#{username}:#{password}")
  end

  defp request!(sock, request) do
    :ok = :ssl.send(sock, request)

    case recv_response(sock) do
      {:ok, response} -> response
      {:error, reason} -> flunk("proxied request failed: #{inspect(reason)}")
    end
  end

  # Read one HTTP/1.1 response (head + Content-Length body), keep-alive safe.
  # A CONNECT 200 has no body and no Content-Length → complete at end of head.
  defp recv_response(sock, acc \\ <<>>) do
    if response_complete?(acc) do
      {:ok, acc}
    else
      case :ssl.recv(sock, 0, 5_000) do
        {:ok, bytes} -> recv_response(sock, acc <> bytes)
        {:error, :closed} when acc != <<>> -> {:ok, acc}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp response_complete?(<<>>), do: false

  defp response_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, body] ->
        if bytes =~ ~r/transfer-encoding:\s*chunked/i do
          String.contains?(body, "0\r\n\r\n")
        else
          byte_size(body) >= content_length_of(head)
        end

      _ ->
        false
    end
  end

  defp content_length_of(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "content-length" do
            case Integer.parse(String.trim(v)) do
              {n, _} -> n
              _ -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  defp proxy_plain_request(port, request) do
    sock = tcp_connect!(port)
    :ok = :gen_tcp.send(sock, request)
    response = tcp_recv_all(sock, <<>>)
    :gen_tcp.close(sock)
    response
  end

  defp tcp_recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> tcp_recv_all(sock, acc <> bytes)
      {:error, _closed_or_timeout} -> acc
    end
  end

  # Read exactly `size` bytes of tunnel payload from the TLS client socket.
  defp recv_tunnel_bytes(sock, size, acc \\ <<>>) do
    if byte_size(acc) >= size do
      {:ok, acc}
    else
      case :ssl.recv(sock, 0, 5_000) do
        {:ok, bytes} -> recv_tunnel_bytes(sock, size, acc <> bytes)
        {:error, reason} -> {:error, {reason, acc}}
      end
    end
  end

  # ── raw TCP echo upstream (CONNECT relay target, no HTTP) ────────────────

  defp start_tcp_echo_upstream! do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn(fn -> echo_accept_loop(listener) end)

    ExUnit.Callbacks.on_exit(fn -> :gen_tcp.close(listener) end)

    %{listener: listener, port: port}
  end

  defp echo_accept_loop(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        handler =
          spawn(fn ->
            receive do
              {:go, s} -> echo_serve_loop(s)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        echo_accept_loop(listener)

      {:error, _} ->
        :ok
    end
  end

  defp echo_serve_loop(sock) do
    case :gen_tcp.recv(sock, 0, 30_000) do
      {:ok, bytes} ->
        _ = :gen_tcp.send(sock, "ECHO:" <> bytes)
        echo_serve_loop(sock)

      {:error, _} ->
        :gen_tcp.close(sock)
    end
  end

  # ── raw plain-HTTP upstream with request-head capture ────────────────────

  defp start_plain_upstream!(body) do
    # Unlinked on purpose: heads are read via on_exit-adjacent assertions and
    # the handler processes outlive individual requests.
    {:ok, heads_agent} = Agent.start(fn -> [] end)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])

    spawn(fn -> h1_accept_loop(listener, hits, heads_agent, body) end)

    ExUnit.Callbacks.on_exit(fn ->
      :gen_tcp.close(listener)
      if Process.alive?(heads_agent), do: Agent.stop(heads_agent)
    end)

    %{
      listener: listener,
      port: port,
      hits: hits,
      body: body,
      heads: fn -> Agent.get(heads_agent, & &1) end
    }
  end

  defp h1_accept_loop(listener, hits, heads_agent, body) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        :counters.add(hits, 1, 1)

        handler =
          spawn(fn ->
            receive do
              {:go, s} -> h1_serve_loop(s, heads_agent, body)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        h1_accept_loop(listener, hits, heads_agent, body)

      {:error, _} ->
        :ok
    end
  end

  defp h1_serve_loop(sock, heads_agent, body) do
    case read_h1_request(sock, <<>>) do
      :closed ->
        :ok

      {:ok, head} ->
        if Process.alive?(heads_agent) do
          Agent.update(heads_agent, &[head | &1])
        end

        resp =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: keep-alive\r\n\r\n" <> body

        _ = :gen_tcp.send(sock, resp)
        h1_serve_loop(sock, heads_agent, body)
    end
  end

  defp read_h1_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        {:ok, binary_part(acc, 0, idx)}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, bytes} -> read_h1_request(sock, acc <> bytes)
          {:error, _} -> :closed
        end
    end
  end
end
