defmodule AlterneraProxy.Integration.SecureIngressH2cTest do
  @moduledoc """
  HTTP/2 prior-knowledge INSIDE the TLS leg (feature 029, amending
  `contracts/listener_behavior.md` §6's "no HTTP/2 on the proxy leg").

  The endpoint's ALPN offers only http/1.1, so an H2 client reaches the
  secure ingress the same way it reaches the plain port: by writing the
  preface. That preface used to be refused and the connection closed, which
  stranded every h2c client behind the companion byte relay — the relay is
  verbatim, so a local client's cleartext h2c simply becomes the TLS leg's
  payload.

  Two things are asserted here, and they fail independently:

    1. The preface is dispatched at all (rather than closed).
    2. The upstream comes from the `host` header, not `:authority`. A
       forward-proxy h2c client sets `:authority` to whatever address it
       dialed the proxy AT — through a relay that is the RELAY's address, so
       the port-only `authority_points_to_self?/1` check cannot see the loop
       and the proxy would dial straight back into the relay. This test
       reproduces that exactly: the listener runs on an ephemeral port, so
       `:authority` never matches the configured proxy port.

  The client is hand-rolled rather than Mint: `Mint.HTTP2.initiate/5` derives
  `:scheme` from the transport, and the case under test is an h2c client
  (`:scheme` = "http") whose bytes happen to arrive inside TLS.
  """

  use AlterneraProxy.DataCase, async: false

  import Bitwise
  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.SSL.ProxyClientCertStore
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TrafficRepo

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @empty_settings <<0::24, 0x4::8, 0x0::8, 0::1, 0::31>>
  @h2_http1_1_required 0x0D

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    # The limiter counts 407s per source IP across the whole run; without this
    # a sibling secure-ingress file's failures turn these connections into
    # 429s and the failure looks like an h2 bug.
    AuthRateLimiter.clear_all()
    on_exit(&AuthRateLimiter.clear_all/0)

    # H1-only outbound, so the H2→H1 bridge serves the plaintext origin below
    # — the `http2_http1` shape. Without it the codec opens an h2c stream to
    # an HTTP/1.1 server and dies with :frame_size_error, which would be a
    # test-fixture failure dressed up as an ingress one.
    tenant = set_tenant!(create_tenant(), %{allowed_outbound_protocols: [:http1, :https1]})

    proxy_user =
      create_proxy_user(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

    register_cert!(tenant, proxy_user)
    :ok = ProxyClientCertStore.refresh()

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      tenant: tenant,
      proxy_user: proxy_user,
      # Minted at create (`:password` is among the methods) and surfaced ONCE.
      password: proxy_user.__metadata__[:plaintext_password]
    }
  end

  describe "h2c prior-knowledge on the TLS leg" do
    test "a cert-authenticated h2c connection is served, with the upstream from `host`", ctx do
      origin = start_plain_origin!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      path = "/h2c-tls-leg-#{System.unique_integer([:positive])}"

      # `:authority` is the address the client dialed the PROXY at — the
      # relay's stand-in here — and `host` carries the real upstream. Dialing
      # `:authority` would loop back into this very listener.
      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}")

      assert {:ok, status} = recv_h2_status(sock),
             "the TLS leg must serve the h2c connection, not close it"

      assert status == "200"

      assert :counters.get(origin.hits, 1) == 1,
             "the request must reach the host-header upstream, not `:authority`"

      :ssl.close(sock)
    end

    test "an unauthenticated h2c connection is refused with GOAWAY(HTTP_1_1_REQUIRED)", ctx do
      # No client certificate, no IP-authenticated tenant and no credentials in
      # the first HEADERS frame. The TLS leg 407s unauthenticated H1, so
      # admitting anonymous H2 would be a hole that exists only because H2 has
      # no 407 — it must refuse, and say why in a way a compliant client can
      # act on.
      origin = start_plain_origin!()
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

      path = "/h2c-anon-#{System.unique_integer([:positive])}"
      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}")

      assert {:ok, error_code} = recv_h2_goaway(sock),
             "an unauthenticated h2c connection must be refused with GOAWAY, not a bare close"

      assert error_code == @h2_http1_1_required,
             "GOAWAY must carry HTTP_1_1_REQUIRED (0x0D) so the client retries over HTTP/1.1"

      assert :counters.get(origin.hits, 1) == 0
      :ssl.close(sock)
    end

    test "without a certificate, credentials in the first HEADERS authenticate the connection",
         ctx do
      # The plain port's fallback: a password-only h2c client must not have to
      # move to the cleartext port to send its credentials.
      origin = start_plain_origin!()
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

      path = "/h2c-tls-password-#{System.unique_integer([:positive])}"

      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}",
        proxy_auth: basic(ctx.proxy_user.username, ctx.password)
      )

      assert {:ok, "200"} = recv_h2_status(sock)
      assert :counters.get(origin.hits, 1) == 1

      # The handshake's pending row is materialized with its TLS facts, not
      # replaced by a bare H2 row.
      assert [[true, tls_version, "basic"]] =
               assert_eventually(
                 fn ->
                   rows =
                     traffic_rows(
                       "SELECT tls_to_proxy, tls_version, auth_method " <>
                         "FROM inbound_connections WHERE tenant_id = $1",
                       [Ecto.UUID.dump!(ctx.tenant.id)]
                     )

                   assert rows != []
                   rows
                 end,
                 timeout: 10_000
               )

      assert tls_version != nil
      :ssl.close(sock)
    end

    test "without a certificate, wrong credentials are refused and counted", ctx do
      origin = start_plain_origin!()
      before_failures = AuthRateLimiter.get_failure_count("127.0.0.1")
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

      path = "/h2c-tls-wrong-#{System.unique_integer([:positive])}"

      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}",
        proxy_auth: basic(ctx.proxy_user.username, "not-the-password")
      )

      assert {:ok, @h2_http1_1_required} = recv_h2_goaway(sock)
      assert :counters.get(origin.hits, 1) == 0
      assert AuthRateLimiter.get_failure_count("127.0.0.1") > before_failures
      :ssl.close(sock)
    end
  end

  describe "auth_match :all with a :password extra (the relay target's shape)" do
    setup ctx do
      # Same certificate, stricter policy: the cert identifies the user and the
      # password is still owed on the request. This is what the load-test relay
      # target ("Tunnel mTLS+Password") uses.
      updated =
        ctx.proxy_user
        |> Ash.Changeset.for_update(:update, %{auth_match: :all})
        |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      :ok = ProxyClientCertStore.refresh()
      %{proxy_user: updated}
    end

    test "credentials in the first HEADERS satisfy the owed password", ctx do
      origin = start_plain_origin!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      path = "/h2c-strict-ok-#{System.unique_integer([:positive])}"

      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}",
        proxy_auth: basic(ctx.proxy_user.username, ctx.password)
      )

      assert {:ok, "200"} = recv_h2_status(sock),
             "a cert whose registration owes :password must be served once the " <>
               "request carries matching credentials — H2's equivalent of the H1 head check"

      assert :counters.get(origin.hits, 1) == 1

      :ssl.close(sock)
    end

    test "a missing password is refused with GOAWAY, not served", ctx do
      origin = start_plain_origin!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      path = "/h2c-strict-missing-#{System.unique_integer([:positive])}"
      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}")

      assert {:ok, @h2_http1_1_required} = recv_h2_goaway(sock),
             "the owed :password factor must not be silently dropped"

      assert :counters.get(origin.hits, 1) == 0,
             "a refused connection must never reach the upstream"

      :ssl.close(sock)
    end

    test "the rpsr/1 channel preamble satisfies the owed password (030 D14)", ctx do
      # The D14 trio's third row: the same :all user that GOAWAYs a
      # credential-less direct h2c client (above) and accepts credentials in
      # the first HEADERS frame (above) must ALSO accept the connection when
      # the relay's channel preamble carried the credential — h2c behind a
      # byte relay has no other credential path.
      origin = start_plain_origin!()

      path = "/h2c-preamble-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.proxy_user.username, ctx.password}
        )

      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}")

      assert {:ok, "200"} = recv_h2_status(sock),
             "a preamble-satisfied :password must serve h2c without credentials " <>
               "in the HEADERS frame"

      assert :counters.get(origin.hits, 1) == 1

      :ssl.close(sock)
    end

    test "a wrong password is refused", ctx do
      origin = start_plain_origin!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      path = "/h2c-strict-wrong-#{System.unique_integer([:positive])}"

      # `auth_match: :all` requires the password to resolve to the SAME proxy
      # user the certificate identified — credentials that resolve to nobody
      # (or to somebody else) are not a partial pass.
      send_h2_request!(sock, ctx.port, path, "127.0.0.1:#{origin.port}",
        proxy_auth: basic(ctx.proxy_user.username, "definitely-not-the-password")
      )

      assert {:ok, @h2_http1_1_required} = recv_h2_goaway(sock)
      assert :counters.get(origin.hits, 1) == 0

      :ssl.close(sock)
    end
  end

  ## ── minimal h2 client over the TLS leg ──────────────────────────────────

  defp traffic_rows(sql, params) do
    case TrafficRepo.query(sql, params) do
      {:ok, %{rows: rows}} -> rows
      {:error, error} -> flunk("inbound_connections query failed: #{inspect(error)}")
    end
  end

  defp basic(username, password),
    do: "Basic " <> Base.encode64("#{username}:#{password}")

  defp send_h2_request!(sock, proxy_port, path, upstream_authority, opts \\ []) do
    auth_headers =
      case Keyword.get(opts, :proxy_auth) do
        nil -> []
        value -> [{"proxy-authorization", value}]
      end

    headers =
      [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "localhost:#{proxy_port}"},
        {":path", path},
        {"host", upstream_authority}
      ] ++ auth_headers

    {:ok, block, _codec} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)

    # END_STREAM ||| END_HEADERS on stream 1.
    frame = encode_frame(0x1, 0x1 ||| 0x4, 1, block)
    :ok = :ssl.send(sock, @preface <> @empty_settings <> frame)
  end

  defp recv_h2_status(sock) do
    case await_frame(sock, 0x1, <<>>, deadline()) do
      {:ok, _flags, _stream_id, block} ->
        {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)

        status =
          Enum.find_value(decoded, fn
            {":status", v} -> v
            _ -> nil
          end)

        {:ok, status}

      {:error, _reason} = error ->
        error
    end
  end

  defp recv_h2_goaway(sock) do
    case await_frame(sock, 0x7, <<>>, deadline()) do
      {:ok, _flags, _stream_id, <<_r::1, _last::31, error_code::32, _rest::binary>>} ->
        {:ok, error_code}

      {:ok, _flags, _stream_id, payload} ->
        {:error, {:malformed_goaway, payload}}

      {:error, _reason} = error ->
        error
    end
  end

  # Read until a frame of `want_type` arrives, skipping the server's SETTINGS,
  # WINDOW_UPDATE and anything else that legitimately precedes it.
  defp await_frame(sock, want_type, buf, deadline) do
    case take_frame(buf) do
      {:ok, ^want_type, flags, stream_id, payload, _rest} ->
        {:ok, flags, stream_id, payload}

      {:ok, _other_type, _flags, _stream_id, _payload, rest} ->
        await_frame(sock, want_type, rest, deadline)

      :incomplete ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout}
        else
          case :ssl.recv(sock, 0, remaining) do
            {:ok, bytes} -> await_frame(sock, want_type, buf <> bytes, deadline)
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  defp take_frame(<<len::24, type::8, flags::8, _r::1, stream_id::31, rest::binary>>)
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), tail::binary>> = rest
    {:ok, type, flags, stream_id, payload, tail}
  end

  defp take_frame(_buf), do: :incomplete

  defp encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 10_000

  ## ── cleartext origin ────────────────────────────────────────────────────

  defp start_plain_origin! do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])

    spawn(fn -> origin_accept_loop(listener, hits) end)
    on_exit(fn -> :gen_tcp.close(listener) end)

    %{port: port, hits: hits}
  end

  defp origin_accept_loop(listener, hits) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        handler = spawn(fn -> origin_serve(sock, hits) end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> :ok
          {:error, _} -> :gen_tcp.close(sock)
        end

        origin_accept_loop(listener, hits)

      {:error, _closed} ->
        :ok
    end
  end

  defp origin_serve(sock, hits) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, _head} ->
        :counters.add(hits, 1, 1)
        body = "h2c-origin"

        _ =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n" <>
              "Connection: close\r\n\r\n" <> body
          )

        :gen_tcp.close(sock)

      {:error, _} ->
        :gen_tcp.close(sock)
    end
  end
end
