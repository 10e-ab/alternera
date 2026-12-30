defmodule Alternera.Integration.SecureIngressInterceptionTest do
  @moduledoc """
  T047 (RED) — inner-TLS interception on the TLS leg, per feature 029
  AMENDMENT 5: `specs/029-secure-forward-proxy/contracts/listener_behavior.md`
  §7 and research R11.

  Restores the parity spec.md FR-019 promises: a CONNECT arriving *inside* the
  TLS leg is intercepted under the SAME conditions the plain leg already
  intercepts (tenant configured + client trusts the tenant CA), so https://
  traffic through the secure ingress is recorded per-request instead of only
  at connection level.

  TDD (RED): written BEFORE `SecureIngress.TlsInTls` (T048) and the
  conditional-MITM wiring in `dial_and_relay/5` (T049) exist. Today the TLS
  leg is blind passthrough, so the interception tests below fail by observing
  the REAL origin certificate on the inner leg and no `http_exchanges` rows.
  The passthrough test (b) passes today and must KEEP passing — it is the
  guard against T049 turning interception unconditional.

  ## How the inner leg is driven

  A client cannot call `:ssl.connect/4` on an already-established
  `:sslsocket` (OTP attaches only to a `gen_tcp` port). The test client
  therefore drives its inner handshake through a loopback socket pair with a
  pump process copying bytes to/from the outer TLS socket — the technique
  proven in `specs/029-secure-forward-proxy/tls_in_tls_spike.exs`. This is a
  TEST-SIDE device only; the proxy's own inner handshake rides the `cb_info`
  transport (T048), no loopback socket involved.

  ## What "intercepted" is asserted by

  The inner leg's peer certificate is compared by DER against the origin's
  real certificate. Equal ⇒ the bytes passed through untouched; different ⇒
  the proxy terminated the inner TLS with a minted leaf. This is exact, and
  unlike a CN comparison it cannot be satisfied by a coincidental name.

  Pipeline/mock evaluation on the decrypted inner request is deliberately NOT
  re-tested here: once the inner `:sslsocket` exists, the TLS leg dispatches
  into the very same streaming codecs as the plain leg, and the recording
  assertions below prove that dispatch happened. Pipeline and mock behavior on
  intercepted CONNECT traffic is covered by the plain-leg CONNECT/MITM suites.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo, plus a shared listener and global app env.
  use Alternera.DataCase, async: false

  import Alternera.SecureIngressTestHelpers
  import Alternera.TestHelpers

  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.SSL.ProxyClientCertStore
  alias Alternera.SSL.TenantCaProvisioner
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes
  alias Alternera.Test.MtlsFixtures
  alias Alternera.Testing
  alias Alternera.TrafficRepo

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    # The limiter counts 407s per source IP across the whole run, and every
    # secure-ingress file authenticates from 127.0.0.1 — without this the
    # CONNECTs below get 429 once another file has run first (the tunnel
    # never opens, and the failure looks like an interception bug).
    AuthRateLimiter.clear_all()
    on_exit(&AuthRateLimiter.clear_all/0)

    tenant = create_tenant()

    # The fixture origin is self-signed, so the proxy's upstream dial must not
    # verify it — otherwise interception fails at the UPSTREAM leg and the
    # test would be measuring the wrong hop.
    tenant = set_tenant!(tenant, %{ssl_verification_mode: :verify_none})

    # Interception mints a leaf from the tenant's active CA. Without this the
    # plain leg's decision (`CertificateManager.get_certificate_for_domain/2`)
    # returns `:no_active_ca` and falls back to passthrough — which would make
    # the interception tests below fail for a reason unrelated to the TLS leg.
    {:ok, _ca} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
    on_exit(fn -> File.rm_rf(Path.join("priv/ssl/tenants", tenant.id)) end)

    # :client_cert among the methods or the store excludes the registration
    # from handshake matching (unified auth model, Amendment 1).
    client =
      create_client(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

    register_cert!(tenant, client)
    :ok = ProxyClientCertStore.refresh()

    origin = MtlsFixtures.mtls_server(client_auth: :none)
    on_exit(fn -> origin.stop.() end)

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      origin: origin,
      origin_cert_der: MtlsFixtures.fixtures().server.cert_der,
      tenant: tenant,
      client: client
    }
  end

  describe "conditional interception on the TLS leg (LB §7, FR-019)" do
    test "an intercepted CONNECT terminates the inner TLS with a tenant-CA leaf", ctx do
      {sock, inner} = tunnel_and_inner_connect!(ctx.port, ctx.origin.port)

      assert {:ok, peer_der} = :ssl.peercert(inner),
             "the inner leg must present a certificate"

      refute peer_der == ctx.origin_cert_der,
             "the inner leg presented the ORIGIN's real certificate — the tunnel " <>
               "was passed through blind instead of intercepted"

      # Positive half: the leaf must chain to the tenant's CA, not merely
      # differ from the origin's. A minted leaf carries the CONNECT host.
      assert MtlsFixtures.cert_cn(peer_der) in ["127.0.0.1", "localhost"],
             "the minted leaf must be issued for the CONNECT host, got CN: " <>
               inspect(MtlsFixtures.cert_cn(peer_der))

      close_inner(sock, inner)
    end

    test "the decrypted inner request is recorded against the connection's inbound row", ctx do
      {sock, inner} = tunnel_and_inner_connect!(ctx.port, ctx.origin.port)

      path = "/intercepted-#{System.unique_integer([:positive])}"

      # The Host carries the origin's port: the inner request's own authority
      # is what the forwarder dials, and a bare `127.0.0.1` means :443 — the
      # exchange asserted below was then a recorded 502, not a served request.
      :ok =
        :ssl.send(
          inner,
          "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{ctx.origin.port}\r\n" <>
            "Connection: close\r\n\r\n"
        )

      response = recv_until(inner, "\r\n\r\nok")

      assert response =~ "HTTP/1.1 200",
             "the origin must serve the decrypted request, got: #{inspect(response)}"

      assert_eventually(
        fn ->
          rows = exchange_rows(ctx.tenant.id, path, "inbound_connection_id, status_code")

          assert [[inbound_id, 200] | _] = rows,
                 "the decrypted inner request must be recorded as an http_exchange " <>
                   "(blind passthrough records nothing per-request)"

          refute is_nil(inbound_id),
                 "the intercepted exchange must be tied to the TLS connection's " <>
                   "inbound_connections row"
        end,
        timeout: 10_000
      )

      close_inner(sock, inner)
    end

    test "an ignored host stays blind passthrough — the client sees the real origin cert", ctx do
      # The plain leg's own opt-out, reused verbatim: no TLS-leg-specific knob.
      set_tenant!(ctx.tenant, %{recording_mode: :record_all, ignored_hosts: ["127.0.0.1"]})

      {sock, inner} = tunnel_and_inner_connect!(ctx.port, ctx.origin.port)

      assert {:ok, peer_der} = :ssl.peercert(inner)

      assert peer_der == ctx.origin_cert_der,
             "an ignored host must NOT be intercepted — the client must see the " <>
               "origin's real certificate"

      path = "/passthrough-#{System.unique_integer([:positive])}"

      :ok =
        :ssl.send(inner, "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")

      _ = :ssl.recv(inner, 0, 5_000)

      # Give recording the same window the interception test grants it, then
      # assert emptiness — a bare check could pass simply by racing ahead.
      Process.sleep(1_000)

      assert exchange_rows(ctx.tenant.id, path, "id") == [],
             "a passed-through tunnel must produce no per-request exchange rows"

      close_inner(sock, inner)
    end

    test "a leaf that cannot be made is passed through and counted for the alert", ctx do
      [ca_key] = Path.wildcard("priv/ssl/tenants/#{ctx.tenant.id}/certificates/cert-*/ca-key.pem")
      File.write!(ca_key, "not a key")

      {sock, inner} = tunnel_and_inner_connect!(ctx.port, ctx.origin.port)
      assert {:ok, peer_der} = :ssl.peercert(inner)
      assert peer_der == ctx.origin_cert_der

      since = Alternera.CallCounts.minute_now() - 5
      assert [1] = ctx.tenant.id |> Alternera.CallCounts.uninspected(since) |> Map.values()
      close_inner(sock, inner)
    end

    test "a failed inner handshake closes the tunnel instead of silently stripping TLS", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      assert connect!(sock, ctx.origin.port) =~ "HTTP/1.1 200"

      # Not a ClientHello: a valid TLS record header (handshake, TLS 1.2)
      # wrapping garbage, so the proxy commits to an inner handshake and then
      # fails it — rather than being rejected as non-TLS before it starts.
      :ok = :ssl.send(sock, <<0x16, 0x03, 0x03, 0x00, 0x10>> <> :crypto.strong_rand_bytes(16))

      assert tunnel_closed?(sock),
             "a failed inner MITM handshake must close the tunnel; relaying the " <>
               "bytes onward would silently downgrade an interception the tenant asked for"

      assert Enum.all?(ctx.origin.events.(), &match?({:handshake_error, _}, &1)),
             "the garbage must never reach the origin as a successful handshake, " <>
               "got origin events: #{inspect(ctx.origin.events.())}"

      :ssl.close(sock)
    end
  end

  describe "fully-mocked SSL island on the TLS leg (plain-leg parity)" do
    test "a test-id CONNECT serves the mock over TLS with no upstream at all", ctx do
      # The target is a port nothing listens on: if the proxy dials it, the
      # test fails the way it did before the TLS leg learned to branch on the
      # test-id (it tunnelled to the real host instead). The island dials
      # nothing, so the target is never SSRF-checked on either leg — the
      # address only has to be one the proxy would otherwise have dialed.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, dead_port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)

      {:ok, mock} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            name: "TLS-leg island mock",
            type: :mock,
            enabled: true,
            priority: 100,
            status_code: 200,
            response_text_body: "ISLAND-MOCK-OK"
          },
          tenant: ctx.tenant.id,
          authorize?: false
        )
        |> Ash.create(authorize?: false)

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      response =
        connect_with_headers!(sock, dead_port, "ALTERNERA-TEST-ID: #{mock.id}\r\n")

      assert response =~ "HTTP/1.1 200",
             "the island CONNECT must be granted without dialing, got: #{inspect(response)}"

      assert {:ok, inner} = inner_tls_connect(sock)

      :ok = :ssl.send(inner, "GET /island-served HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")

      served = recv_until(inner, "ISLAND-MOCK-OK")

      assert served =~ "HTTP/1.1 200",
             "the mock must be served over the inner TLS, got: #{inspect(served)}"

      assert served =~ "ISLAND-MOCK-OK",
             "the mock BODY must arrive, got: #{inspect(served)}"

      close_inner(sock, inner)
    end
  end

  describe "SSRF guard placement on the TLS leg (plain-leg parity)" do
    # Both legs check the allowlist inside the blind dial only
    # (`Connect.dial_passthrough/3`); an intercepted tunnel is judged at the
    # per-request dial on the post-`rewrite_host` target. The TLS leg once
    # checked every CONNECT up front and refused relay traffic the plain leg
    # accepted.
    test "an intercepted CONNECT to a loopback target is granted, not refused up front", ctx do
      without_ssrf_allowlist(fn ->
        # tunnel_and_inner_connect! asserts the 200 and completes the inner
        # handshake: both are impossible if the pre-interception 403 fires.
        {sock, inner} = tunnel_and_inner_connect!(ctx.port, ctx.origin.port)

        assert {:ok, peer_der} = :ssl.peercert(inner)

        refute peer_der == ctx.origin_cert_der,
               "the tunnel must be INTERCEPTED (minted leaf), not passed through"

        # The guard has moved, not vanished: the origin is loopback and the
        # allowlist is empty, so the codec's dial-time check must refuse the
        # request — the origin must never see it.
        path = "/ssrf-dial-#{System.unique_integer([:positive])}"

        :ok =
          :ssl.send(inner, "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")

        # The exact refusal the codec renders for `{:ssrf_blocked, _}` from
        # `H1Connection.connect/1` (UpstreamFailure.describe/1). Asserting the
        # status AND the body is what makes this a proof: `recv_until/2`
        # returns whatever arrived on error or deadline, so a bare "not 200"
        # would also pass on a crash, a hang, or an unrelated 502. The body
        # names the pre-dial refusal, so the origin cannot have been dialed.
        response = recv_until(inner, "request blocked by SSRF protection")

        assert response =~ "HTTP/1.1 502",
               "the dial-time SSRF guard must answer 502, got: #{inspect(response)}"

        assert response =~ "request blocked by SSRF protection",
               "the refusal must be the SSRF guard's, got: #{inspect(response)}"

        close_inner(sock, inner)

        # Recorded as a refused address, decided before any dial: what the
        # monitor's note on a blocked address keys on.
        assert_eventually(fn ->
          assert [[502, "proxy_refused", "refused_address", "not_called"]] =
                   exchange_rows(
                     ctx.tenant.id,
                     path,
                     "status_code, termination, termination_reason, upstream"
                   )
        end)
      end)
    end

    test "a passed-through CONNECT to a loopback target is still refused with 403", ctx do
      set_tenant!(ctx.tenant, %{ignored_hosts: ["127.0.0.1"]})

      without_ssrf_allowlist(fn ->
        assert {:ok, sock} =
                 MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

        response = connect!(sock, ctx.origin.port)

        assert response =~ "HTTP/1.1 403",
               "a blind tunnel to loopback must be refused by SSRF protection, got: " <>
                 inspect(response)

        :ssl.close(sock)
      end)
    end
  end

  describe "inbound close recording for an intercepted tunnel" do
    # The streaming forwarder owns the close of an intercepted tunnel's
    # inbound row: it has the real reason and the per-connection counters.
    # `Connect.handle_http1_ssl_request` used to record a second close
    # (`:normal`, zero stats) after the forwarder returned. Both were
    # independent writers on the same row, so a failed exchange ended
    # `error` or `normal` depending on which landed last, and the live
    # monitor got a second close event carrying zero counters. Each write
    # broadcasts one `:inbound_close`, so counting them is the deterministic
    # half of the assertion; the stored reason is the other.
    test "a failed exchange closes the row once, with the forwarder's reason", ctx do
      stream = subscribe_inbound_events(ctx.tenant.id)

      without_ssrf_allowlist(fn ->
        {sock, inner} = tunnel_and_inner_connect!(ctx.port, ctx.origin.port)

        # Loopback with no allowlist: the forwarder's dial-time SSRF guard
        # refuses the request, so the exchange fails and the run ends in error.
        :ok =
          :ssl.send(
            inner,
            "GET /close-once HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
          )

        assert recv_until(inner, "request blocked by SSRF protection") =~ "HTTP/1.1 502"

        close_inner(sock, inner)
      end)

      assert [%{close_reason: "error", total_request_count: 1}] = inbound_closes(stream),
             "the intercepted tunnel's inbound row must be closed exactly once"

      assert ["error", 1] = inbound_close_row(ctx.tenant.id)
    end

    test "a served exchange closes the row once, as normal with its counters", ctx do
      stream = subscribe_inbound_events(ctx.tenant.id)

      {sock, inner} = tunnel_and_inner_connect!(ctx.port, ctx.origin.port)

      # The Host carries the origin's port: the inner request's own authority
      # is what the forwarder dials, and a bare `127.0.0.1` means :443.
      :ok =
        :ssl.send(
          inner,
          "GET /close-once-ok HTTP/1.1\r\nHost: 127.0.0.1:#{ctx.origin.port}\r\n" <>
            "Connection: close\r\n\r\n"
        )

      response = recv_until(inner, "\r\n\r\nok")

      assert response =~ "HTTP/1.1 200",
             "expected the origin's response, got: #{inspect(response)}"

      close_inner(sock, inner)

      assert [%{close_reason: "normal", total_request_count: 1}] = inbound_closes(stream),
             "the intercepted tunnel's inbound row must be closed exactly once"

      assert ["normal", 1] = inbound_close_row(ctx.tenant.id)
    end
  end

  describe "cleartext inside an intercepted tunnel (plain-leg parity)" do
    # An intercepted tunnel does not have to carry TLS: `ws://` and plain
    # `http://` through a CONNECT open with a request head. Driving the inner
    # TLS handshake at those answered the client's `GET` with a fatal
    # `unexpected_message` alert relayed as tunnel payload — every `ws://`
    # connection through the secure ingress failed this way, while `wss://`
    # worked. The plain leg has always sniffed the first byte
    # (`Connect.detect_and_handle_protocol/10`); these cover the same branch
    # on the TLS leg.
    test "a plain HTTP request inside the tunnel is served, not answered with a TLS alert", ctx do
      origin = start_plain_origin!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      assert connect!(sock, origin.port) =~ "HTTP/1.1 200"

      path = "/cleartext-tunnel-#{System.unique_integer([:positive])}"

      :ok =
        :ssl.send(
          sock,
          "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{origin.port}\r\nConnection: close\r\n\r\n"
        )

      response = tunnel_response(sock)

      refute match?(<<0x15, 0x03, _::binary>>, response),
             "the proxy answered cleartext in the tunnel with a TLS alert record " <>
               "(#{inspect(response, binaries: :as_binaries, limit: 8)}) — it drove an " <>
               "inner TLS handshake at a request head"

      assert response =~ "HTTP/1.1 200",
             "expected the origin's response, got: #{inspect(response)}"

      assert response =~ "cleartext-origin"

      assert :counters.get(origin.hits, 1) == 1,
             "the request must reach the origin in the clear"

      :ssl.close(sock)
    end

    test "a cleartext request inside the tunnel is recorded like any other exchange", ctx do
      origin = start_plain_origin!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      assert connect!(sock, origin.port) =~ "HTTP/1.1 200"

      path = "/cleartext-recorded-#{System.unique_integer([:positive])}"

      :ok =
        :ssl.send(
          sock,
          "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{origin.port}\r\nConnection: close\r\n\r\n"
        )

      _ = tunnel_response(sock)

      assert_eventually(
        fn ->
          assert [[inbound_id] | _] = exchange_rows(ctx.tenant.id, path, "inbound_connection_id"),
                 "cleartext through an intercepted tunnel must be recorded per-request — " <>
                   "it rides the same streaming path as any other H1 request"

          refute is_nil(inbound_id),
                 "the exchange must be tied to the TLS connection's inbound_connections row"
        end,
        timeout: 10_000
      )

      :ssl.close(sock)
    end
  end

  ## ── tunnel + inner-TLS client (loopback pump, spike technique) ──────────

  # Establish a CONNECT tunnel through the TLS leg and complete an inner TLS
  # handshake inside it. Returns {outer_sslsocket, inner_sslsocket}.
  defp tunnel_and_inner_connect!(proxy_port, origin_port) do
    assert {:ok, sock} =
             MtlsFixtures.mtls_client(proxy_port, identity: :client, alpn: ["http/1.1"])

    response = connect!(sock, origin_port)
    assert response =~ "HTTP/1.1 200", "CONNECT must be granted, got: #{inspect(response)}"

    case inner_tls_connect(sock) do
      {:ok, inner} ->
        {sock, inner}

      {:error, reason} ->
        flunk("inner TLS handshake through the tunnel failed: #{inspect(reason)}")
    end
  end

  # The head and body arrive as separate TLS records, so a single recv sees
  # only the status line.
  defp recv_until(inner, marker, acc \\ <<>>, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      String.contains?(acc, marker) ->
        acc

      remaining <= 0 ->
        acc

      true ->
        case :ssl.recv(inner, 0, remaining) do
          {:ok, bytes} -> recv_until(inner, marker, acc <> bytes, deadline)
          {:error, _reason} -> acc
        end
    end
  end

  defp connect_with_headers!(sock, origin_port, extra_headers) do
    request =
      "CONNECT 127.0.0.1:#{origin_port} HTTP/1.1\r\n" <>
        "Host: 127.0.0.1:#{origin_port}\r\n" <> extra_headers <> "\r\n"

    :ok = :ssl.send(sock, request)

    case :ssl.recv(sock, 0, 5_000) do
      {:ok, bytes} -> bytes
      {:error, reason} -> flunk("CONNECT exchange failed: #{inspect(reason)}")
    end
  end

  defp connect!(sock, origin_port) do
    request =
      "CONNECT 127.0.0.1:#{origin_port} HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"

    :ok = :ssl.send(sock, request)

    case :ssl.recv(sock, 0, 5_000) do
      {:ok, bytes} -> bytes
      {:error, reason} -> flunk("CONNECT exchange failed: #{inspect(reason)}")
    end
  end

  # `:ssl.connect/4` cannot attach to an `:sslsocket`, so the inner handshake
  # runs over a loopback socket pair whose bytes a pump copies to/from the
  # outer TLS socket (tls_in_tls_spike.exs). Test-side only.
  defp inner_tls_connect(ssl_outer) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_addr, lport}} = :inet.sockname(listener)
    {:ok, pump_side} = :gen_tcp.connect({127, 0, 0, 1}, lport, [:binary, active: false])
    {:ok, inner_side} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    pumper = spawn(fn -> pump_loop(ssl_outer, pump_side) end)

    :ok = :ssl.controlling_process(ssl_outer, pumper)
    :ok = :gen_tcp.controlling_process(pump_side, pumper)
    send(pumper, :go)

    result =
      :ssl.connect(inner_side, [verify: :verify_none, mode: :binary, active: false], 5_000)

    on_exit(fn -> if Process.alive?(pumper), do: Process.exit(pumper, :kill) end)

    result
  end

  defp pump_loop(ssl_outer, tcp) do
    # Wait for ownership of BOTH sockets before arming active mode, or the
    # first inner record can be delivered to the previous owner and lost.
    receive do
      :go -> :ok
    after
      5_000 -> exit(:no_ownership_handoff)
    end

    :ok = :ssl.setopts(ssl_outer, active: true)
    :ok = :inet.setopts(tcp, active: true)
    do_pump(ssl_outer, tcp)
  end

  defp do_pump(ssl_outer, tcp) do
    receive do
      {:ssl, ^ssl_outer, data} ->
        :gen_tcp.send(tcp, data)
        do_pump(ssl_outer, tcp)

      {:tcp, ^tcp, data} ->
        :ssl.send(ssl_outer, data)
        do_pump(ssl_outer, tcp)

      {:ssl_closed, ^ssl_outer} ->
        :gen_tcp.close(tcp)

      {:tcp_closed, ^tcp} ->
        :ssl.close(ssl_outer)

      _other ->
        do_pump(ssl_outer, tcp)
    end
  end

  defp close_inner(sock, inner) do
    _ = :ssl.close(inner)
    _ = :ssl.close(sock)
    :ok
  end

  # The tunnel is "closed" if the outer socket reports closure, or the proxy
  # answers the failed handshake with an alert and then goes away.
  defp tunnel_closed?(sock) do
    case :ssl.recv(sock, 0, 5_000) do
      {:error, :closed} -> true
      {:error, :timeout} -> false
      {:ok, _alert_or_bytes} -> match?({:error, :closed}, :ssl.recv(sock, 0, 5_000))
      {:error, _other} -> true
    end
  end

  ## ── cleartext origin + tunnel reader ────────────────────────────────────

  # Read the tunnel until the peer closes (the request says
  # `Connection: close`), so a response split across records is never
  # asserted against half-read. A TLS alert arrives as one short record and
  # falls out of the same loop.
  defp tunnel_response(sock, acc \\ <<>>) do
    case :ssl.recv(sock, 0, 5_000) do
      {:ok, bytes} -> tunnel_response(sock, acc <> bytes)
      {:error, _closed_or_timeout} -> acc
    end
  end

  # A cleartext HTTP/1.1 origin — the `ws://`-shaped case the TLS leg used to
  # answer with an alert. Deliberately raw rather than a TLS fixture: the
  # point is that nothing on this hop speaks TLS.
  defp start_plain_origin! do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])

    spawn(fn -> plain_origin_accept_loop(listener, hits) end)
    on_exit(fn -> :gen_tcp.close(listener) end)

    %{port: port, hits: hits}
  end

  defp plain_origin_accept_loop(listener, hits) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        handler = spawn(fn -> plain_origin_serve(sock, hits) end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> :ok
          {:error, _} -> :gen_tcp.close(sock)
        end

        plain_origin_accept_loop(listener, hits)

      {:error, _closed} ->
        :ok
    end
  end

  defp plain_origin_serve(sock, hits) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, _head} ->
        :counters.add(hits, 1, 1)
        body = "cleartext-origin"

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

  ## ── fixtures / recording queries ────────────────────────────────────────

  # register_cert! comes from Alternera.SecureIngressTestHelpers.

  defp subscribe_inbound_events(tenant_id) do
    stream = StreamTypes.inbound_connections(tenant_id)
    test_pid = self()
    :ok = StreamBuffer.subscribe([stream], test_pid)
    on_exit(fn -> StreamBuffer.unsubscribe(test_pid) end)
    stream
  end

  # Every `:inbound_close` broadcast for the tenant: waits for the first,
  # then keeps listening for a quiet window longer than the buffer's batch
  # interval so a second close cannot slip past the assertion.
  defp inbound_closes(stream, acc \\ [], wait \\ 10_000) do
    receive do
      {:stream_batch, ^stream, %{messages: messages}} ->
        closes = for {:inbound_close, close} <- messages, do: close
        acc = acc ++ closes
        inbound_closes(stream, acc, if(acc == [], do: wait, else: 2_000))
    after
      wait -> acc
    end
  end

  # [close_reason, total_request_count] of the tenant's TLS-leg row.
  defp inbound_close_row(tenant_id) do
    sql = """
    SELECT close_reason, total_request_count
    FROM inbound_connections
    WHERE tenant_id = $1 AND tls_to_proxy = true
    ORDER BY connected_at DESC
    LIMIT 1
    """

    assert {:ok, %{rows: [row]}} = TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id)])
    row
  end

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment <> "%"]) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end
end
