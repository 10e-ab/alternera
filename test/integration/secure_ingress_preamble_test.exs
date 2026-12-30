defmodule Alternera.Integration.SecureIngressPreambleTest do
  @moduledoc """
  T005/T006 (feature 030) — `rpsr/1` channel auth on the secure ingress, per
  `specs/030-relay-channel-auth/contracts/preamble_protocol.md` and research
  D3–D8/D13.

  The headline: a client requiring cert+password (`auth_match: :all`)
  authenticates through the relay's channel preamble for EVERY inner
  protocol — h2c included, which today is refused with
  `:password_credentials_required` because HPACK cannot be spliced.

  TDD (RED, Phase 3.2): written BEFORE the ingress advertises `rpsr/1`. The
  `rpsr_connect!/2` helper asserts the negotiated protocol, so every preamble
  test fails on today's `["http/1.1"]`-only ALPN list — the expected failing
  state until T008/T009 land. The `http/1.1` regression guards at the bottom
  must pass BEFORE and AFTER.
  """

  use Alternera.DataCase, async: false

  import Bitwise
  import Alternera.SecureIngressTestHelpers, except: [start_plain_upstream!: 1]
  import Alternera.TestHelpers

  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.Settings.Defaults
  alias Alternera.Test.MtlsFixtures
  alias Alternera.TrafficRepo

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @empty_settings <<0::24, 0x4::8, 0x0::8, 0::1, 0::31>>

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    # Refusal tests below feed the limiter for 127.0.0.1 on purpose — clear
    # per test so accumulation never turns a 407/close assertion into a 429.
    AuthRateLimiter.clear_all()
    on_exit(&AuthRateLimiter.clear_all/0)

    # H1-only outbound so the H2→H1 bridge serves the plaintext origin for
    # the h2c cases (the `http2_http1` load-test shape).
    tenant = set_tenant!(create_tenant(), %{allowed_outbound_protocols: [:http1, :https1]})

    # THE fixture this feature exists for: cert+password, both required.
    client =
      create_client(tenant, %{
        auth_methods: [:password, :client_cert],
        auth_match: :all,
        display_name: "Tunnel mTLS+Password (test)",
        # The relay's own user: it may assert the end client's address.
        relay_client_address: true
      })

    password = client.__metadata__[:plaintext_password]

    registration = register_cert!(tenant, client)
    refresh_cert_store!()

    upstream = start_plain_upstream!("preamble-upstream-ok")

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      upstream: upstream,
      tenant: tenant,
      client: client,
      password: password,
      registration: registration
    }
  end

  ## ═══ T005 — happy paths ═══════════════════════════════════════════════

  describe "cert+password :all satisfied on the channel (D4)" do
    test "h2c prior-knowledge succeeds with the credential in the preamble ONLY", ctx do
      # The headline case: today this refuses with GOAWAY(HTTP_1_1_REQUIRED)
      # because nothing can put the password inside HPACK. The preamble and
      # the h2 preface ride ONE send — the relay's coalesced over-read (D2).
      path = "/preamble-h2c-#{System.unique_integer([:positive])}"

      frames =
        @preface <>
          @empty_settings <>
          h2_headers_frame(ctx.port, path, "127.0.0.1:#{ctx.upstream.port}")

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password},
          client_ip: "10.1.2.3",
          client_port: 54_321,
          trailing: frames
        )

      assert {:ok, "200"} = recv_h2_status(sock),
             "the owed :password must be satisfied by the channel credential — " <>
               "h2c has no other credential path through a byte relay"

      :ssl.close(sock)
    end

    test "H1 absolute-form succeeds with NO proxy-authorization anywhere in the request", ctx do
      path = "/preamble-h1-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password}
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "channel-authenticated H1 must be served without per-request credentials, " <>
               "got: #{inspect(resp)}"

      assert resp =~ ctx.upstream.body
      :ssl.close(sock)

      # The relayed stream is verbatim: nothing may inject a header upstream.
      head = assert_captured_head(ctx.upstream, path)

      refute head =~ ~r/proxy-authorization/i,
             "no proxy-authorization header may exist anywhere in the relayed request"
    end

    test "CONNECT establishes a tunnel on the channel-authenticated connection", ctx do
      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password}
        )

      connect_head =
        "CONNECT 127.0.0.1:#{ctx.upstream.port} HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{ctx.upstream.port}\r\n\r\n"

      resp = request!(sock, connect_head)

      assert resp =~ "200 Connection Established",
             "CONNECT must be authorized by the channel credential (no per-request " <>
               "password re-demand, D4.2), got: #{inspect(resp)}"

      # Plain HTTP through the passthrough tunnel proves it actually relays.
      tunneled =
        request!(
          sock,
          "GET /tunneled HTTP/1.1\r\nHost: 127.0.0.1:#{ctx.upstream.port}\r\nConnection: close\r\n\r\n"
        )

      assert tunneled =~ "HTTP/1.1 200"
      assert tunneled =~ ctx.upstream.body
      :ssl.close(sock)
    end

    test "rows are born fully attributed: cert+basic, asserted client-ip, rpsr/1 (D7/D8)",
         ctx do
      path = "/preamble-recorded-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password},
          client_ip: "203.0.113.7",
          client_port: 61_234
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)

      assert row.auth_method == "cert+basic",
             "a cert channel that satisfied :password via preamble records the " <>
               "combination method (D8), got: #{inspect(row.auth_method)}"

      assert row.client_ip == "203.0.113.7",
             "the asserted client-ip is the row's client_ip on an authenticated " <>
               "channel (D7), got: #{inspect(row.client_ip)}"

      assert row.alpn_protocol == "rpsr/1"
      assert row.client_id == ctx.client.id
    end

    # TLS-7 in docs/PROXY_SECURITY_REVIEW.md: being authenticated is not
    # enough to choose the address the row records.
    test "without the permission the observed address is recorded, not the asserted one",
         ctx do
      ctx.client
      |> Ash.Changeset.for_update(:update, %{relay_client_address: false}, authorize?: false)
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      path = "/preamble-unpermitted-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password},
          client_ip: "203.0.113.7",
          client_port: 61_234
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200"), "the channel itself is still served"
      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)
      assert row.client_ip == "127.0.0.1"
      assert row.client_id == ctx.client.id
    end
  end

  describe "password-only channel — no certificate (Option B, D3)" do
    setup ctx do
      pw_user =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Password-only relay user",
          relay_client_address: true
        })

      %{pw_user: pw_user, pw_password: pw_user.__metadata__[:plaintext_password]}
    end

    test "H1 succeeds, connection-scoped, attributed to the password method", ctx do
      path = "/preamble-pwonly-h1-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.pw_user.username, ctx.pw_password},
          client_ip: "198.51.100.4"
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path, [], "keep-alive"))

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "a password-only user must authenticate by preamble credential alone " <>
               "(Option B), got: #{inspect(resp)}"

      # Connection-scoped: a SECOND request on the same connection needs no
      # credentials either.
      path2 = "/preamble-pwonly-h1b-#{System.unique_integer([:positive])}"
      resp2 = request!(sock, absolute_get(ctx.upstream.port, path2, [], "keep-alive"))
      assert String.starts_with?(resp2, "HTTP/1.1 200")
      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)
      assert row.auth_method == "basic", "the password method attributes the row (D8)"
      assert row.client_ip == "198.51.100.4"
      assert row.client_id == ctx.pw_user.id
    end

    test "a password-only user without the permission is recorded at the observed address",
         ctx do
      plain =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Password-only user, no relay permission"
        })

      path = "/preamble-pwonly-unpermitted-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {plain.username, plain.__metadata__[:plaintext_password]},
          client_ip: "198.51.100.4"
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)
      assert row.client_ip == "127.0.0.1"
      assert row.client_id == plain.id
    end

    # The client's allowed networks are a second layer over the channel
    # credential too, as over a per-request password: checked against the
    # OBSERVED peer address (127.0.0.1 here), never the asserted one.
    test "a credential from outside the client's allowed networks refuses", ctx do
      confined =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Password-only, confined",
          relay_client_address: true,
          allowed_networks: ["203.0.113.0/24"]
        })

      failures_before = AuthRateLimiter.get_failure_count("127.0.0.1")

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {confined.username, confined.__metadata__[:plaintext_password]},
          # An asserted address inside the networks does not stand in for
          # the observed one.
          client_ip: "203.0.113.7"
        )

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "a password confined to other networks must not open a channel"

      assert_eventually(fn ->
        assert AuthRateLimiter.get_failure_count("127.0.0.1") > failures_before
      end)
    end

    test "a credential from inside the client's allowed networks succeeds", ctx do
      confined =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Password-only, loopback network",
          allowed_networks: ["127.0.0.0/8"]
        })

      path = "/preamble-pwonly-networks-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {confined.username, confined.__metadata__[:plaintext_password]}
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200"), "got: #{inspect(resp)}"
      :ssl.close(sock)
    end

    test "h2c succeeds for the password-only user", ctx do
      path = "/preamble-pwonly-h2c-#{System.unique_integer([:positive])}"

      frames =
        @preface <>
          @empty_settings <>
          h2_headers_frame(ctx.port, path, "127.0.0.1:#{ctx.upstream.port}")

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.pw_user.username, ctx.pw_password},
          trailing: frames
        )

      assert {:ok, "200"} = recv_h2_status(sock)
      :ssl.close(sock)
    end
  end

  ## ═══ T006 — refusals, precedence, attribution, regression ═════════════

  describe "refusals close without writing bytes and feed the limiter (D5/D6)" do
    test "a cert channel owing :password refuses a credential-less preamble", ctx do
      sock = rpsr_connect!(ctx.port, identity: :client)

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "the missing owed credential is exactly what the channel exists to " <>
               "carry — refuse, don't fall back to per-request auth"
    end

    test "a wrong password refuses and feeds the AuthRateLimiter", ctx do
      failures_before = AuthRateLimiter.get_failure_count("127.0.0.1")

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, "definitely-not-the-password"}
        )

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000)

      assert_eventually(fn ->
        assert AuthRateLimiter.get_failure_count("127.0.0.1") > failures_before,
               "every preamble refusal must count an auth failure against the " <>
                 "OBSERVED peer IP (D6)"
      end)
    end

    test "a valid credential for a DIFFERENT user refuses (cert channel, :all)", ctx do
      other = create_client(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {other.username, other.__metadata__[:plaintext_password]}
        )

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "under :all the credential must resolve to the SAME client as the cert"
    end

    test "a present-but-INVALID credential refuses even when nothing is owed", ctx do
      # A cert-only (:any) user owes no password — but a wrong credential is
      # evidence of misconfiguration and always refuses (D5, both tables).
      cert_only =
        create_client(ctx.tenant, %{
          auth_methods: [:client_cert],
          auth_match: :any,
          display_name: "Cert-only"
        })

      register_cert!(ctx.tenant, cert_only, cert_pem: MtlsFixtures.stranger_client().cert_pem)
      refresh_cert_store!()

      sock =
        rpsr_connect!(ctx.port,
          identity: :stranger,
          auth: {"nobody", "wrong"}
        )

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "present-but-invalid always refuses — never redundant-and-ignored"
    end

    test "no cert + credential for a cert+password :all user refuses (the cert IS missing)",
         ctx do
      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.client.username, ctx.password}
        )

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "the credential names a user whose policy requires a client cert this " <>
               "connection did not present (D3) — the preamble never substitutes for it"
    end

    test "an oversized preamble is refused", ctx do
      raw = "RPSR/1\r\nx-fill: " <> String.duplicate("a", 5_000) <> "\r\n\r\n"
      sock = rpsr_connect!(ctx.port, identity: :client, preamble: raw)

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000)
    end

    test "an unregistered cert is still refused at handshake — FR-009 regression guard", ctx do
      # Deactivate the shared-fixture registration's twin? No — use a cert
      # that never had one. The preamble must never get a chance to rescue a
      # failed certificate.
      hits_before = :counters.get(ctx.upstream.hits, 1)

      result =
        case MtlsFixtures.mtls_client(ctx.port,
               identity: :stranger,
               alpn: ["rpsr/1", "http/1.1"]
             ) do
          {:error, reason} ->
            {:error, reason}

          {:ok, sock} ->
            _ = :ssl.send(sock, build_preamble(auth: {ctx.client.username, ctx.password}))
            outcome = :ssl.recv(sock, 0, 5_000)
            :ssl.close(sock)
            outcome
        end

      assert match?({:error, _}, result),
             "a presented-but-unmatched cert offering rpsr/1 must be refused at " <>
               "handshake (029 FR-009), got: #{inspect(result)}"

      assert :counters.get(ctx.upstream.hits, 1) == hits_before
    end
  end

  describe "preamble credential wins over ambient IP match (D13)" do
    setup ctx do
      # User B: IP-authenticated, allowlisting the address every test
      # connection observes. Without D13 the channel would silently
      # authenticate as B and ignore the explicit credential.
      user_b =
        create_client(ctx.tenant, %{
          auth_methods: [:ip],
          auth_match: :any,
          display_name: "Ambient IP user B"
        })

      create_proxy_ip(user_b, ctx.tenant, "127.0.0.1")

      # The IP cache is global ETS that outlives the sandbox rollback —
      # scrub B's entry so 127.0.0.1 doesn't stay ambient-authenticated for
      # every later test in the run.
      scrub_ip_cache_on_exit("127.0.0.1")

      user_a =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Credentialed user A"
        })

      %{user_a: user_a, password_a: user_a.__metadata__[:plaintext_password], user_b: user_b}
    end

    test "a credential for A from B's allowlisted IP authenticates as A", ctx do
      path = "/preamble-d13-a-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.user_a.username, ctx.password_a}
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)

      assert row.client_id == ctx.user_a.id,
             "the explicit credential selects the identity — the ambient allowlist " <>
               "match for B must not override it (D13)"
    end

    test "an INVALID credential from the allowlisted IP refuses — no fallback to B", ctx do
      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.user_a.username, "wrong-password"}
        )

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "an invalid credential must refuse outright, never silently switch " <>
               "identity to the IP-matched user (D13)"
    end
  end

  describe ":all {ip, password} via preamble (D13 — policy is never bypassed)" do
    # Own describe: IPs are globally unique, so this cannot coexist with the
    # D13 describe's user-B allowlist entry for 127.0.0.1.
    test "the allowlist is enforced against the OBSERVED address", ctx do
      # Passing case: allowlist contains the observed 127.0.0.1.
      both_user =
        create_client(ctx.tenant, %{
          auth_methods: [:password, :ip],
          auth_match: :all,
          display_name: "ip+password :all (allowlisted)"
        })

      create_proxy_ip(both_user, ctx.tenant, "127.0.0.1")
      scrub_ip_cache_on_exit("127.0.0.1")

      path = "/preamble-d13-c-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {both_user.username, both_user.__metadata__[:plaintext_password]}
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      # Refusal case: an :all {ip, password} user whose allowlist does NOT
      # contain the observed address — the credential is valid, the policy
      # still fails. No relaying around IP restrictions (D13: identity
      # selection, never policy bypass). Asserting a client-ip on the
      # allowlist must not help (Q2).
      strict_user =
        create_client(ctx.tenant, %{
          auth_methods: [:password, :ip],
          auth_match: :all,
          display_name: "ip+password :all (elsewhere)"
        })

      create_proxy_ip(strict_user, ctx.tenant, "192.0.2.55")
      scrub_ip_cache_on_exit("192.0.2.55")

      sock2 =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {strict_user.username, strict_user.__metadata__[:plaintext_password]},
          client_ip: "192.0.2.55"
        )

      assert {:error, :closed} = :ssl.recv(sock2, 0, 5_000),
             ":all's :ip member is checked against the OBSERVED peer address — " <>
               "a valid credential (or an asserted client-ip) must not bypass it"
    end
  end

  describe "anonymous channel (no cert, no credential — D3/D7)" do
    test "the connection proceeds under per-request auth; the asserted client-ip is IGNORED",
         ctx do
      pw_user =
        create_client(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      path = "/preamble-anon-#{System.unique_integer([:positive])}"

      # A preamble with attribution but no credential: the channel stays
      # anonymous, downstream per-request auth must work exactly as today.
      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          client_ip: "10.66.66.66",
          client_port: 4711
        )

      resp =
        request!(
          sock,
          absolute_get(
            ctx.upstream.port,
            path,
            [basic_auth_header(pw_user.username, pw_user.__metadata__[:plaintext_password])]
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "an anonymous rpsr/1 channel proceeds like today's no-cert TLS leg, " <>
               "got: #{inspect(resp)}"

      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)

      assert row.client_ip == "127.0.0.1",
             "an asserted client-ip on an ANONYMOUS channel must be ignored — " <>
               "honoring it would let any client spoof recorded IPs by offering the " <>
               "ALPN token (D7 spoof guard); got: #{inspect(row.client_ip)}"
    end

    test "an asserted client-ip does NOT satisfy an :ip-method user (Q2)", ctx do
      ip_user =
        create_client(ctx.tenant, %{
          auth_methods: [:ip],
          auth_match: :any,
          display_name: "IP-only, far away"
        })

      create_proxy_ip(ip_user, ctx.tenant, "10.9.9.9")
      scrub_ip_cache_on_exit("10.9.9.9")

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          client_ip: "10.9.9.9"
        )

      result = try_request(sock, absolute_get(ctx.upstream.port, "/q2-spoof"))
      :ssl.close(sock)

      refute match?({:ok, <<"HTTP/1.1 200", _::binary>>}, result),
             "IP-based AUTHENTICATION must use the observed peer address only — " <>
               "the asserted client-ip is attribution, never auth evidence (Q2); " <>
               "got: #{inspect(result)}"
    end
  end

  describe "http/1.1 fallback is byte-for-byte 029 (regression guard)" do
    test "a cert-only user works over http/1.1 with no preamble", ctx do
      cert_only =
        create_client(ctx.tenant, %{auth_methods: [:client_cert], auth_match: :any})

      register_cert!(ctx.tenant, cert_only, cert_pem: MtlsFixtures.stranger_client().cert_pem)
      refresh_cert_store!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :stranger, alpn: ["http/1.1"])

      assert {:ok, "http/1.1"} = :ssl.negotiated_protocol(sock)

      resp = request!(sock, absolute_get(ctx.upstream.port, "/fallback-cert-only"))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)
    end

    test "the :all user is still satisfied by a per-request header over http/1.1", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock,
          absolute_get(
            ctx.upstream.port,
            "/fallback-all-header",
            [basic_auth_header(ctx.client.username, ctx.password)]
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "the 029 per-request password path must survive unchanged for " <>
               "http/1.1-negotiated connections"

      :ssl.close(sock)
    end
  end

  describe ":secure_relay licensing gates the rpsr/1 token" do
    test "the token is offered when the relay is licensed", ctx do
      put_boot_feature(:secure_relay, true)

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["rpsr/1", "http/1.1"])

      assert {:ok, "rpsr/1"} = :ssl.negotiated_protocol(sock)
      :ssl.close(sock)
    end

    test "an unlicensed install falls the relay back to http/1.1, not to a channel", ctx do
      put_boot_feature(:secure_relay, false)

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["rpsr/1", "http/1.1"])

      assert {:ok, "http/1.1"} = :ssl.negotiated_protocol(sock),
             "withholding rpsr/1 must degrade to ordinary proxying, not break the TLS leg — " <>
               "secure ingress itself is free"

      # And the degraded connection is a plain 029 one: no channel identity,
      # so the :all user's password comes per request.
      resp =
        request!(
          sock,
          absolute_get(
            ctx.upstream.port,
            "/unlicensed-relay-fallback",
            [basic_auth_header(ctx.client.username, ctx.password)]
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)
    end

    test "a relay that speaks only rpsr/1 is refused at ALPN negotiation", ctx do
      put_boot_feature(:secure_relay, false)

      assert {:error, {:tls_alert, {:no_application_protocol, _}}} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["rpsr/1"])
    end
  end

  describe "limiter gate and transport classification (review findings 1+2)" do
    test "a blocked IP is refused before credential evaluation and not re-counted", ctx do
      for _ <- 1..12, do: AuthRateLimiter.record_failure("127.0.0.1")
      assert AuthRateLimiter.blocked?("127.0.0.1")
      failures_at_block = AuthRateLimiter.get_failure_count("127.0.0.1")

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password}
        )

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "a blocked IP must be refused with zero bytes even with VALID " <>
               "credentials — the gate runs before any bcrypt verification"

      assert AuthRateLimiter.get_failure_count("127.0.0.1") == failures_at_block,
             ":rate_limited is the limiter refusing — re-recording it would " <>
               "extend the block indefinitely"
    end

    test "a channel whose IP is blocked while its password waits is told apart", ctx do
      # Every place to verify a password from this address is taken
      # (`AuthRateLimiter.check_password/2`), so the channel's waits.
      test = self()

      holders =
        for _ <- 1..Defaults.failed_auth_max_attempts() do
          spawn_link(fn ->
            AuthRateLimiter.check_password("127.0.0.1", fn ->
              send(test, :holding)
              receive do: (:go -> :ok)
            end)
          end)
        end

      for _ <- holders, do: assert_receive(:holding, 5_000)

      ref =
        :telemetry_test.attach_event_handlers(test, [[:alternera, :secure_ingress, :preamble]])

      on_exit(fn -> :telemetry.detach(ref) end)

      sock =
        rpsr_connect!(ctx.port, identity: :client, auth: {ctx.client.username, ctx.password})

      assert {:error, :timeout} = :ssl.recv(sock, 0, 300)
      for _ <- 1..12, do: AuthRateLimiter.record_failure("127.0.0.1")
      Enum.each(holders, &send(&1, :go))

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000)

      assert_receive {[:alternera, :secure_ingress, :preamble], ^ref, _,
                      %{result: :refused, reason: :rate_limited}},
                     5_000
    end

    test "a blocked IP with NO credential is still admitted", ctx do
      # The limiter guards credential evaluation, nothing else. A channel
      # that presents no credential verifies nothing, and the peer is a relay
      # whose address is shared by every client behind it — refusing it would
      # let one client's failures elsewhere blackhole them all, while the
      # identical client on 029's http/1.1 is admitted with no gate at all.
      cert_only =
        create_client(ctx.tenant, %{
          auth_methods: [:client_cert],
          auth_match: :any,
          display_name: "Cert-only, nothing owed"
        })

      register_cert!(ctx.tenant, cert_only, cert_pem: MtlsFixtures.stranger_client().cert_pem)
      refresh_cert_store!()

      for _ <- 1..12, do: AuthRateLimiter.record_failure("127.0.0.1")
      assert AuthRateLimiter.blocked?("127.0.0.1")

      sock = rpsr_connect!(ctx.port, identity: :stranger)

      resp = request!(sock, absolute_get(ctx.upstream.port, "/blocked-no-credential"))

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "a credential-less channel must not be refused by the limiter, " <>
               "got: #{inspect(resp)}"

      :ssl.close(sock)
    end

    test "a transport failure before the preamble does NOT feed the limiter", ctx do
      failures_before = AuthRateLimiter.get_failure_count("127.0.0.1")

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port,
                 identity: :client,
                 alpn: ["rpsr/1", "http/1.1"]
               )

      assert {:ok, "rpsr/1"} = :ssl.negotiated_protocol(sock)
      # Vanish before any preamble byte — the {:preamble_read, :closed}
      # refusal is network weather, not credential evidence.
      :ssl.close(sock)

      :timer.sleep(500)

      assert AuthRateLimiter.get_failure_count("127.0.0.1") == failures_before,
             "a reset before the preamble must not count as an auth failure — " <>
               "a flaky relay in a reconnect loop would 429-block all its users"
    end
  end

  describe "per-request Proxy-Authorization is IGNORED on a relay channel" do
    setup ctx do
      channel_user =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Relay-configured channel user",
          relay_client_address: true
        })

      other_user =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Some other client"
        })

      %{
        channel_user: channel_user,
        channel_password: channel_user.__metadata__[:plaintext_password],
        other_user: other_user,
        other_password: other_user.__metadata__[:plaintext_password]
      }
    end

    test "H1: a VALID credential for another user does not re-point the connection", ctx do
      # The relay authenticates the channel and IS the identity for
      # everything it carries. Honoring a client-supplied credential would
      # verify an arbitrary password on every request — an unmetered
      # guessing oracle whose success is observable through the served
      # tenant's rules — and could serve another tenant on a row and a
      # connection-quota slot claimed for this one.
      path = "/ignored-h1-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.channel_user.username, ctx.channel_password},
          client_ip: "198.51.100.9"
        )

      resp =
        request!(
          sock,
          absolute_get(ctx.upstream.port, path, [
            basic_auth_header(ctx.other_user.username, ctx.other_password)
          ])
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "the request must still be served, got: #{inspect(resp)}"

      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)

      assert row.client_id == ctx.channel_user.id,
             "the CHANNEL user must serve — a client-supplied credential may never " <>
               "select a different client"

      assert row.client_ip == "198.51.100.9"
    end

    test "H1: a WRONG password is ignored, not answered with 407", ctx do
      # No credential verification happens on this path at all, so a wrong
      # password is neither an error nor a guess that costs the proxy a
      # bcrypt round.
      path = "/ignored-h1-bad-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.channel_user.username, ctx.channel_password}
        )

      resp =
        request!(
          sock,
          absolute_get(ctx.upstream.port, path, [
            basic_auth_header(ctx.other_user.username, "definitely-not-the-password")
          ])
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "a wrong per-request password must not turn an authenticated channel " <>
               "into a 407, got: #{inspect(resp)}"

      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)
      assert row.client_id == ctx.channel_user.id
    end

    test "H1: an ip-only user's courtesy credential is ignored", ctx do
      # The shape that broke system tests through the relay: basic-mode
      # helpers attach proxy-authorization to every request, and an
      # :ip-method user's credential can never verify.
      ip_user =
        create_client(ctx.tenant, %{
          auth_methods: [:ip],
          auth_match: :any,
          display_name: "IP-authed client behind the relay"
        })

      path = "/ignored-h1-iponly-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.channel_user.username, ctx.channel_password}
        )

      resp =
        request!(
          sock,
          absolute_get(ctx.upstream.port, path, [
            basic_auth_header(ip_user.username, "anything")
          ])
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "an :ip-method user's header must not refuse the channel, got: #{inspect(resp)}"

      :ssl.close(sock)
    end

    test "H1: a credential-less request rides the channel identity", ctx do
      path = "/ignored-h1-none-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.channel_user.username, ctx.channel_password}
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)
      assert row.client_id == ctx.channel_user.id
    end

    test "CONNECT: a client-supplied credential does not re-point the tunnel", ctx do
      sock =
        rpsr_connect!(ctx.port,
          identity: :none,
          auth: {ctx.channel_user.username, ctx.channel_password}
        )

      connect_head =
        "CONNECT 127.0.0.1:#{ctx.upstream.port} HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{ctx.upstream.port}\r\n" <>
          basic_auth_header(ctx.other_user.username, ctx.other_password) <> "\r\n\r\n"

      resp = request!(sock, connect_head)

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "the tunnel is established under the channel identity, got: #{inspect(resp)}"

      :ssl.close(sock)
    end
  end

  describe "over-read fragment routing and attribution (review findings 4+9)" do
    test "a 2-byte h2c preface fragment in the over-read still routes to h2c", ctx do
      # The relay coalesces preamble + whatever its first client Read
      # returned; "PR" is a legal over-read. Without the read-more branch
      # this dispatched to H1 permanently and the completed preface died as
      # :invalid_request_line.
      path = "/override-pri-#{System.unique_integer([:positive])}"

      frames =
        @preface <>
          @empty_settings <>
          h2_headers_frame(ctx.port, path, "127.0.0.1:#{ctx.upstream.port}")

      <<fragment::binary-size(2), rest::binary>> = frames

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password},
          trailing: fragment
        )

      # The rest of the preface arrives as a separate TLS record.
      :ok = :ssl.send(sock, rest)

      assert {:ok, "200"} = recv_h2_status(sock),
             "a fragmented preface must be re-read and routed to h2c, not H1"

      :ssl.close(sock)
    end

    test "the asserted client-port is recorded beside the asserted client-ip", ctx do
      path = "/override-port-#{System.unique_integer([:positive])}"

      sock =
        rpsr_connect!(ctx.port,
          identity: :client,
          auth: {ctx.client.username, ctx.password},
          client_ip: "203.0.113.9",
          client_port: 61_235
        )

      resp = request!(sock, absolute_get(ctx.upstream.port, path))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      row = assert_inbound_row_for(ctx.tenant.id, path)

      assert row.client_ip == "203.0.113.9"

      assert row.client_port == 61_235,
             "the asserted pair is recorded together — asserted ip beside the " <>
               "relay's observed ephemeral port would be an address that existed " <>
               "on neither side"
    end
  end

  ## ── minimal h2 client bits (SecureIngressH2cTest pattern) ────────────────

  defp h2_headers_frame(proxy_port, path, upstream_authority) do
    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "localhost:#{proxy_port}"},
      {":path", path},
      {"host", upstream_authority}
    ]

    {:ok, block, _codec} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)

    # END_STREAM ||| END_HEADERS on stream 1.
    <<byte_size(block)::24, 0x1::8, 0x1 ||| 0x4::8, 0::1, 1::31, block::binary>>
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

  defp deadline, do: System.monotonic_time(:millisecond) + 10_000

  # The Authenticator IP cache is global ETS keyed by IP string. It cannot
  # be cleaned with `invalidate_client_cache/1` from on_exit: on_exit
  # callbacks run LIFO, i.e. BEFORE the DataCase sandbox owner stops, so the
  # invalidation's DB reload still SEES the test's uncommitted rows and
  # faithfully re-inserts the entry it just deleted. Delete the ETS keys
  # directly instead — no DB involved, deterministic.
  defp scrub_ip_cache_on_exit(ip) do
    on_exit(fn ->
      table = Authenticator.ip_table_name()
      if :ets.whereis(table) != :undefined, do: :ets.delete(table, ip)
    end)
  end

  ## ── recording query helpers (secure_ingress_scheme_test.exs technique) ───

  defp assert_inbound_row_for(tenant_id, path) do
    inbound_id =
      assert_eventually(
        fn ->
          rows =
            traffic_query(
              "SELECT inbound_connection_id FROM http_exchanges " <>
                "WHERE tenant_id = $1 AND url LIKE $2",
              [Ecto.UUID.dump!(tenant_id), "%" <> path <> "%"]
            )

          assert [[id] | _] = rows, "expected a recorded http_exchange for #{path}"
          assert id != nil, "the exchange must reference its inbound connection"
          id
        end,
        timeout: 10_000
      )

    assert_eventually(
      fn ->
        rows =
          traffic_query(
            "SELECT auth_method, client_ip, client_port, alpn_protocol, client_id " <>
              "FROM inbound_connections WHERE id = $1",
            [inbound_id]
          )

        assert [[auth_method, client_ip, client_port, alpn, pu_id]] = rows

        %{
          auth_method: auth_method,
          client_ip: client_ip,
          client_port: client_port,
          alpn_protocol: alpn,
          client_id: pu_id && Ecto.UUID.load!(pu_id)
        }
      end,
      timeout: 10_000
    )
  end

  defp traffic_query(sql, params) do
    case TrafficRepo.query(sql, params) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end

  ## ── raw plain-HTTP upstream with request-head capture ────────────────────

  defp start_plain_upstream!(body) do
    {:ok, heads_agent} = Agent.start(fn -> [] end)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])

    spawn(fn -> h1_accept_loop(listener, hits, heads_agent, body) end)

    ExUnit.Callbacks.on_exit(fn ->
      :gen_tcp.close(listener)
      if Process.alive?(heads_agent), do: Agent.stop(heads_agent)
    end)

    %{listener: listener, port: port, hits: hits, body: body, heads: heads_agent}
  end

  defp assert_captured_head(upstream, path) do
    assert_eventually(
      fn ->
        head =
          upstream.heads
          |> Agent.get(& &1)
          |> Enum.find(&String.contains?(&1, path))

        assert head, "expected the upstream to have captured a request head for #{path}"
        head
      end,
      timeout: 5_000
    )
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
    case read_h1_head(sock, <<>>) do
      :closed ->
        :ok

      {:ok, head} ->
        Agent.update(heads_agent, &[head | &1])

        resp =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: keep-alive\r\n\r\n" <> body

        _ = :gen_tcp.send(sock, resp)
        h1_serve_loop(sock, heads_agent, body)
    end
  end

  defp read_h1_head(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        {:ok, binary_part(acc, 0, idx)}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, bytes} -> read_h1_head(sock, acc <> bytes)
          {:error, _} -> :closed
        end
    end
  end
end
