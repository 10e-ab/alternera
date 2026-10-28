defmodule AlterneraProxy.Integration.SecureIngressCertAuthTest do
  @moduledoc """
  T010 — cert-authenticated connections on the shared forward-proxy port, per
  `specs/029-secure-forward-proxy/contracts/listener_behavior.md` §2 rows 5–6,
  §3 (connection-scoped identity + the unified auth model's `auth_match :all`
  password enforcement) and §4 (revocation refuses NEW connections only).

  Unified auth model (Phase 3.5b amendment): cert-capable users carry
  `:client_cert` in `auth_methods`; "require both" is expressed as
  `auth_match: :all` over `[:password, :client_cert]`.

  TDD (RED, Phase 3.2): written BEFORE `SSL.ProxyClientCertificate`,
  `SSL.ProxyClientCertStore` and the TLS accept path exist. Setup fails at
  runtime on the missing Ash resource — the expected failing state until
  T013+/T017–T021 land. No struct literals of the missing modules are used
  (runtime calls only), so the file compiles today.

  Every refusal test baselines the happy path FIRST so `{:error, _}` for the
  refused dial can never be satisfied by a dead or cert-less listener.
  """

  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog
  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Proxy.SecureIngress
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.SSL.X509
  alias AlterneraProxy.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag timeout: 120_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    # Earlier secure-ingress files deliberately provoke 407s, each of which
    # records an auth failure for 127.0.0.1 — enough of them and the
    # AuthRateLimiter answers 429 instead of the 407 these tests assert.
    AuthRateLimiter.clear_all()

    upstream = start_plain_upstream!("cert-auth-upstream-ok")

    tenant = create_tenant()

    # :client_cert must be among the methods or the store excludes the
    # registration from handshake matching; :password rides along so the
    # auth_match :all tests below have a real password to present.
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

  describe "matched client certificate (LB §2 row 5, §3)" do
    test "absolute-form request WITHOUT Proxy-Authorization is proxied and answered", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      response = request!(sock, absolute_get(ctx.upstream.port, "/cert-happy"))

      assert String.starts_with?(response, "HTTP/1.1 200"),
             "a matched cert must authenticate the connection (no 407), got: #{inspect(response)}"

      assert response =~ ctx.upstream.body
      :ssl.close(sock)
    end
  end

  describe "server-GENERATED access certificate (amendment 2, T041)" do
    test "a generated cert + returned key authenticate end-to-end on the TLS leg", ctx do
      gen_user =
        create_proxy_user(ctx.tenant, %{
          auth_methods: [:client_cert],
          auth_match: :any,
          display_name: "Generated-cert user"
        })

      generated =
        ProxyClientCertificate
        |> Ash.Changeset.for_create(
          :generate,
          %{name: "e2e-generated", proxy_user_id: gen_user.id, validity_days: 30},
          authorize?: false,
          tenant: ctx.tenant.id
        )
        |> Ash.create!()

      key_pem = generated.__metadata__[:private_key_pem]
      assert is_binary(key_pem) and key_pem =~ "PRIVATE KEY"

      refresh_cert_store!()

      [cert_der] = X509.certificate_ders(generated.cert_pem)
      [{key_type, key_der, :not_encrypted}] = :public_key.pem_decode(key_pem)

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port,
                 identity: :none,
                 alpn: ["http/1.1"],
                 ssl_opts: [certs_keys: [%{cert: cert_der, key: {key_type, key_der}}]]
               )

      response = request!(sock, absolute_get(ctx.upstream.port, "/generated-cert"))

      assert String.starts_with?(response, "HTTP/1.1 200"),
             "a generated cert must authenticate like an uploaded one, got: #{inspect(response)}"

      assert response =~ ctx.upstream.body
      :ssl.close(sock)
    end
  end

  describe "unmatched certificates are refused, never anonymous (FR-009, LB §2 row 6)" do
    test "a stranger cert (never registered) is refused", ctx do
      assert_happy_baseline(ctx)
      assert_cert_refused(ctx, identity: :stranger)
    end

    test "a DEACTIVATED registration is refused", ctx do
      assert_happy_baseline(ctx)
      deactivate_registration!(ctx.registration, ctx.tenant)
      assert_cert_refused(ctx, identity: :client)
    end

    test "a registration whose proxy user is deactivated is refused", ctx do
      assert_happy_baseline(ctx)
      deactivate_proxy_user!(ctx.proxy_user, ctx.tenant)
      assert_cert_refused(ctx, identity: :client)
    end

    test "a registration whose user does NOT select the client_cert method is refused", ctx do
      # Unified auth model: certs only participate in handshake matching
      # while their user has :client_cert among auth_methods (contract §3
      # second amendment) — otherwise refused like any unknown cert.
      assert_happy_baseline(ctx)

      password_only_user =
        create_proxy_user(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      _registration =
        register_cert!(ctx.tenant, password_only_user,
          cert_pem: MtlsFixtures.stranger_client().cert_pem
        )

      refresh_cert_store!()

      assert_cert_refused(ctx, identity: :stranger)
    end

    # The refusal row pairs `host` (the client IP) with the client's own
    # source port, read off the live socket just before it is closed. The
    # database write is fire-and-forget in a spawned task, so a port that
    # failed to resolve would silently stop recording refusals rather than
    # fail anything — the fallback clause's warning is the only signal, and
    # this pins it to never fire on the real handshake path.
    test "a refused dial resolves the client's peer port for the recorded row", ctx do
      Logger.put_module_level(SecureIngress, :warning)
      on_exit(fn -> Logger.delete_module_level(SecureIngress) end)

      assert_happy_baseline(ctx)
      deactivate_registration!(ctx.registration, ctx.tenant)

      log = capture_log(fn -> assert_cert_refused(ctx, identity: :client) end)

      assert log =~ "refusing client certificate"
      refute log =~ "peer port unavailable"
    end

    test "an EXPIRED cert cannot become a registration (create refuses it)", ctx do
      # DEVIATION from the task wording ("expired cert registered"): data-model.md
      # §1 mandates create-time rejection of expired certs (`certificate_expired`),
      # so an expired cert can never BE a registration and the store's handshake
      # `:expired` outcome is unreachable without clock manipulation. The
      # connection-level refusals are covered by the three cases above; here we
      # assert the create refusal that closes the expiry hole.
      expired = MtlsFixtures.expired_client()

      assert {:error, _invalid} =
               ProxyClientCertificate
               |> Ash.Changeset.for_create(:create, %{
                 name: "expired cert #{System.unique_integer([:positive])}",
                 cert_pem: expired.cert_pem,
                 proxy_user_id: ctx.proxy_user.id
               })
               |> Ash.create(authorize?: false, tenant: ctx.tenant.id)
    end
  end

  describe "revocation refuses NEW connections only (FR-011, LB §4)" do
    test "an open cert connection keeps serving after deactivation; a new dial is refused", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp1 = request!(sock, absolute_get(ctx.upstream.port, "/revoke-1", [], "keep-alive"))
      assert String.starts_with?(resp1, "HTTP/1.1 200")

      deactivate_registration!(ctx.registration, ctx.tenant)

      # Open connections are NEVER terminated by registration changes: the
      # existing connection must still serve.
      resp2 = request!(sock, absolute_get(ctx.upstream.port, "/revoke-2", [], "keep-alive"))

      assert String.starts_with?(resp2, "HTTP/1.1 200"),
             "an EXISTING connection must survive revocation (FR-011), got: #{inspect(resp2)}"

      :ssl.close(sock)

      # ...but a NEW connection with the now-deactivated cert is refused.
      assert_cert_refused(ctx, identity: :client)
    end
  end

  describe "auth_match :all over [password, client_cert] (LB §3)" do
    setup ctx do
      other_user =
        create_proxy_user(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Other"
        })

      %{other_user: other_user, other_password: other_user.__metadata__[:plaintext_password]}
    end

    test ":all: cert-only 407s, same-user basic succeeds, different-user 407s",
         ctx do
      # Enforcement is CONNECTION-scoped (the request head that opens the
      # connection's traffic), matching the streaming path's auth model —
      # a 407 closes the connection, exactly as it does for plain-path
      # unauthenticated requests. Each attempt therefore uses a fresh
      # TLS connection.
      require_all_methods!(ctx.proxy_user, ctx.tenant)

      # 1. cert alone is no longer sufficient → 407 (connection then closes)
      assert {:ok, sock1} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp = request!(sock1, absolute_get(ctx.upstream.port, "/require-1", [], "close"))
      assert resp =~ "HTTP/1.1 407", "cert-only request must get 407, got: #{inspect(resp)}"
      :ssl.close(sock1)

      # 2. fresh connection, correct same-user credentials → success
      assert {:ok, sock2} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock2,
          absolute_get(
            ctx.upstream.port,
            "/require-2",
            [basic_auth_header(ctx.proxy_user.username, ctx.password)],
            "close"
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "cert + SAME-user credentials must succeed, got: #{inspect(resp)}"

      :ssl.close(sock2)

      # 3. fresh connection, credentials resolving to a DIFFERENT proxy user → 407
      assert {:ok, sock3} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock3,
          absolute_get(
            ctx.upstream.port,
            "/require-3",
            [basic_auth_header(ctx.other_user.username, ctx.other_password)],
            "close"
          )
        )

      assert resp =~ "HTTP/1.1 407",
             "credentials of a different proxy user must get 407, got: #{inspect(resp)}"

      :ssl.close(sock3)

      # 4. the refusals were per-connection, not sticky: a fresh correct
      # connection still works.
      assert {:ok, sock4} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock4,
          absolute_get(
            ctx.upstream.port,
            "/require-4",
            [basic_auth_header(ctx.proxy_user.username, ctx.password)],
            "close"
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "a fresh correct connection must succeed after refusals, got: #{inspect(resp)}"

      :ssl.close(sock4)
    end

    @tag :capture_log
    test ":all: a blocked source gets 429 and its password is not checked", ctx do
      require_all_methods!(ctx.proxy_user, ctx.tenant)
      credentials = [basic_auth_header(ctx.proxy_user.username, ctx.password)]

      # Baseline: the same request is served before the block.
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp = request!(sock, absolute_get(ctx.upstream.port, "/before-block", credentials))
      assert String.starts_with?(resp, "HTTP/1.1 200")
      :ssl.close(sock)

      Enum.each(1..25, fn _ -> AuthRateLimiter.record_failure("127.0.0.1") end)
      assert AuthRateLimiter.blocked?("127.0.0.1"), "precondition: the IP is rate limited"
      hits = :counters.get(ctx.upstream.hits, 1)

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp = request!(sock, absolute_get(ctx.upstream.port, "/blocked", credentials))

      assert resp =~ "HTTP/1.1 429",
             "a blocked source must not have its password checked, got: #{inspect(resp)}"

      assert :counters.get(ctx.upstream.hits, 1) == hits,
             "a request from a blocked source must not be forwarded"

      :ssl.close(sock)
    end

    test ":any: a Proxy-Authorization header does not displace the cert identity", ctx do
      # Under auth_match :any the cert identity is authoritative and the
      # header is NOT consulted for identity, so even another user's
      # credentials must not cause a 407.
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock,
          absolute_get(
            ctx.upstream.port,
            "/flag-off",
            [basic_auth_header(ctx.other_user.username, ctx.other_password)]
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "with the flag false the cert identity is authoritative, got: #{inspect(resp)}"

      :ssl.close(sock)
    end
  end

  describe "malformed heads answer fast on the password-check path (030 §10.2, D15)" do
    # Defect 2: `tls_leg_require_password/6` treated a NEVER-parseable head as
    # "more bytes coming" and sat silent for the whole head deadline (~20-30s,
    # zero bytes to the client) while every other identity path answered in
    # single-digit ms. The fix must reuse the rejection the other paths
    # produce for the same bytes — behavior parity, not a new error shape.

    test "cert+password :all answers malformed heads exactly like cert-only, fast", ctx do
      # The second head carries SAME-user credentials, exactly like the
      # relay-observed reproduction (spec §10.2: the injected
      # Proxy-Authorization did not help — both heads still hung). With the
      # credential present, the :all policy is satisfiable and the response
      # must be byte-class-identical to the cert-only baseline; without one
      # a 407 would be the (correct) policy answer, not a parity subject.
      malformed_heads = [
        {"unterminated request line", "GET http://localhost:9999/test\r\n"},
        {"complete head with a colon-less header line",
         "GET http://localhost:9999/test HTTP/1.1\r\nHost: localhost:9999\r\n" <>
           basic_auth_header(ctx.proxy_user.username, ctx.password) <>
           "\r\n" <>
           "InvalidHeader without colon\r\n\r\n"}
      ]

      # Baseline: the SAME heads on the cert-only-sufficient (:any) policy —
      # whatever rejection this path produces is the parity target.
      baselines =
        for {label, head} <- malformed_heads, into: %{} do
          {status, elapsed_ms} = timed_response(ctx.port, head)

          assert status != :none,
                 "baseline (#{label}): the cert-only path must answer a malformed head"

          assert elapsed_ms < 2_000,
                 "baseline (#{label}): the cert-only path answers fast (got #{elapsed_ms}ms)"

          {label, status}
        end

      require_all_methods!(ctx.proxy_user, ctx.tenant)

      for {label, head} <- malformed_heads do
        {status, elapsed_ms} = timed_response(ctx.port, head)

        assert status == baselines[label],
               "#{label}: the password-check path must produce the SAME rejection " <>
                 "as the other identity paths (D15 behavior parity) — " <>
                 "want #{inspect(baselines[label])}, got #{inspect(status)}"

        assert elapsed_ms < 2_000,
               "#{label}: a never-parseable head must be answered immediately, " <>
                 "never held to the head deadline (took #{elapsed_ms}ms)"
      end
    end
  end

  # One TLS connection, one malformed head, one measured answer. Returns
  # `{status_line | :none, elapsed_ms}` — `:none` when the connection
  # closed (or timed out) with zero response bytes, which is exactly
  # defect 2's signature.
  defp timed_response(port, head) do
    assert {:ok, sock} = MtlsFixtures.mtls_client(port, identity: :client, alpn: ["http/1.1"])

    started = System.monotonic_time(:millisecond)
    result = try_request(sock, head)
    elapsed = System.monotonic_time(:millisecond) - started
    :ssl.close(sock)

    status =
      case result do
        {:ok, response} when byte_size(response) > 0 ->
          response |> String.split("\r\n", parts: 2) |> hd()

        _ ->
          :none
      end

    {status, elapsed}
  end

  # ── registration / store helpers ──────────────────────────────────────────
  # register_cert!/refresh_cert_store!/deactivate_registration! come from
  # AlterneraProxy.SecureIngressTestHelpers (shared with the sibling suites).

  defp deactivate_proxy_user!(proxy_user, tenant) do
    proxy_user
    |> Ash.Changeset.for_update(:update, %{active: false})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    refresh_cert_store!()
  end

  defp require_all_methods!(proxy_user, tenant) do
    proxy_user
    |> Ash.Changeset.for_update(:update, %{
      auth_methods: [:password, :client_cert],
      auth_match: :all
    })
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    refresh_cert_store!()
  end

  # ── refusal assertions ───────────────────────────────────────────────────

  defp assert_happy_baseline(ctx) do
    assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"]),
           "baseline: the TLS listener must serve the registered cert before " <>
             "a refusal can mean anything"

    resp = request!(sock, absolute_get(ctx.upstream.port, "/baseline"))
    assert String.starts_with?(resp, "HTTP/1.1 200")
    :ssl.close(sock)
  end

  defp assert_cert_refused(ctx, client_opts) do
    hits_before = :counters.get(ctx.upstream.hits, 1)

    case MtlsFixtures.mtls_client(ctx.port, Keyword.put(client_opts, :alpn, ["http/1.1"])) do
      {:error, reason} ->
        # Refused during the handshake — acceptable, as long as it is not a
        # dead listener.
        refute reason == :econnrefused

      {:ok, sock} ->
        # TLS 1.3 may complete the handshake before the server evaluates the
        # client cert — the contract then requires a close, never anonymous
        # service (FR-009).
        result = try_request(sock, absolute_get(ctx.upstream.port, "/must-not-serve"))
        :ssl.close(sock)

        assert match?({:error, _}, result),
               "an unmatched cert must never receive service (FR-009), got: #{inspect(result)}"
    end

    assert :counters.get(ctx.upstream.hits, 1) == hits_before,
           "a refused connection must never contact the upstream"
  end

  # Raw HTTP-over-TLS client helpers (absolute_get/request!/try_request/…)
  # and the hit-counting plain upstream come from
  # AlterneraProxy.SecureIngressTestHelpers.
end
