defmodule ReactiveProxy.Integration.SecureIngressConnectGuardsTest do
  @moduledoc """
  Regression cover for the guards CONNECT-over-TLS must share with the plain
  CONNECT front door. The TLS leg was originally written as a parallel path
  and independently lost all of them:

    * SSRF target validation (`SsrfProtection.validate_connection/3`)
    * the `AuthRateLimiter` brute-force ceiling on 407s
    * tenant connection-quota enforcement (503, not "ignore and tunnel")
    * bracketed IPv6 authorities (`CONNECT [::1]:443`)

  Every refusal asserts the SPECIFIC status it should get, because the
  failure mode being guarded against is a DIFFERENT refusal (or none at
  all) that would otherwise look equally "closed".
  """

  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.SecureIngressTestHelpers
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.AuthRateLimiter
  alias ReactiveProxy.Proxy.ConnectionAdmission
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.SSL.ProxyClientCertStore
  alias ReactiveProxy.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag timeout: 120_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)
    AuthRateLimiter.clear_all()

    tenant = create_tenant()

    proxy_user =
      create_proxy_user(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

    password = proxy_user.__metadata__[:plaintext_password]
    register_cert!(tenant, proxy_user)
    :ok = ProxyClientCertStore.refresh()

    %{port: port} = start_forward_proxy!()

    on_exit(fn -> AuthRateLimiter.clear_all() end)

    %{
      port: port,
      target_port: listening_port!(),
      tenant: tenant,
      proxy_user: proxy_user,
      password: password
    }
  end

  describe "SSRF protection on the TLS leg" do
    test "CONNECT to a non-allowlisted target is refused with 403", ctx do
      # Baseline first: with the test allowlist in place the very same
      # tunnel is established, so the 403 below cannot be an artifact of a
      # broken CONNECT path.
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)
      assert connect_response(sock, "127.0.0.1:#{ctx.target_port}") =~ "HTTP/1.1 200"
      :ssl.close(sock)

      without_ssrf_allowlist(fn ->
        assert {:ok, blocked} = MtlsFixtures.mtls_client(ctx.port, identity: :client)
        response = connect_response(blocked, "127.0.0.1:#{ctx.target_port}")

        assert response =~ "HTTP/1.1 403",
               "loopback CONNECT must be refused by SSRF protection, got: #{inspect(response)}"

        :ssl.close(blocked)
      end)
    end

    test "the cloud metadata address is never tunnelable", ctx do
      without_ssrf_allowlist(fn ->
        assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)
        response = connect_response(sock, "169.254.169.254:80")

        assert response =~ "HTTP/1.1 403",
               "the metadata service must be refused, got: #{inspect(response)}"

        :ssl.close(sock)
      end)
    end
  end

  describe "bracketed IPv6 CONNECT authorities" do
    test "[::1]:port parses as an authority instead of failing as a bad request", ctx do
      without_ssrf_allowlist(fn ->
        assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)
        response = connect_response(sock, "[::1]:#{ctx.target_port}")

        # 403 (SSRF refusing ::1 as loopback) proves the authority PARSED;
        # a 400 would mean split_authority/1 shattered the address.
        assert response =~ "HTTP/1.1 403",
               "a bracketed IPv6 authority must parse, got: #{inspect(response)}"

        :ssl.close(sock)
      end)
    end
  end

  describe "portless CONNECT authorities" do
    test "a bare hostname defaults to 443 instead of being refused", ctx do
      without_ssrf_allowlist(fn ->
        assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)
        response = connect_response(sock, "localhost")

        # 403 means the authority parsed and reached SSRF evaluation on the
        # implied :443; a 400 would be the parity gap with the plain leg,
        # which defaults a portless CONNECT to 443 and tunnels it.
        assert response =~ "HTTP/1.1 403",
               "a portless CONNECT authority must parse, got: #{inspect(response)}"

        :ssl.close(sock)
      end)
    end
  end

  describe "auth rate limiting on the TLS leg" do
    test "an unauthenticated CONNECT records a failure for the client IP", ctx do
      before_count = AuthRateLimiter.get_failure_count("127.0.0.1")

      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none)
      assert connect_response(sock, "127.0.0.1:#{ctx.target_port}") =~ "HTTP/1.1 407"
      :ssl.close(sock)

      assert AuthRateLimiter.get_failure_count("127.0.0.1") > before_count,
             "a 407 on the TLS leg must feed the brute-force limiter"
    end

    test "a blocked IP gets 429 without a credential check", ctx do
      Enum.each(1..25, fn _ -> AuthRateLimiter.record_failure("127.0.0.1") end)
      assert AuthRateLimiter.blocked?("127.0.0.1"), "precondition: the IP is rate limited"

      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none)
      response = connect_response(sock, "127.0.0.1:#{ctx.target_port}")

      assert response =~ "HTTP/1.1 429",
             "a blocked IP must be turned away before credentials are read, got: " <>
               inspect(response)

      :ssl.close(sock)
    end
  end

  describe "tenant connection quota on the TLS leg" do
    test "an over-quota CONNECT is refused with 503 instead of tunneling", ctx do
      set_max_connections!(ctx.tenant, 1)

      # Fill the tenant's single slot from a process that outlives the
      # request (slots are released when their holder dies).
      holder = spawn(fn -> Process.sleep(60_000) end)
      on_exit(fn -> Process.exit(holder, :kill) end)
      assert :ok = ConnectionAdmission.claim_tenant_slot(ctx.tenant.id, holder)

      # A no-cert connection authenticates per request, so the CONNECT
      # itself is where the slot is claimed — the path that used to discard
      # the quota verdict and tunnel anyway.
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none)

      credentials = Base.encode64("#{ctx.proxy_user.username}:#{ctx.password}")

      response =
        connect_response(
          sock,
          "127.0.0.1:#{ctx.target_port}",
          "Proxy-Authorization: Basic #{credentials}\r\n"
        )

      assert response =~ "HTTP/1.1 503",
             "an over-quota tunnel must be refused, got: #{inspect(response)}"

      :ssl.close(sock)
    end
  end

  describe "TLS-in-TLS without a CONNECT" do
    test "a ClientHello as the first application bytes is closed, not answered with 400", ctx do
      # A client configured to speak TLS *to the proxy* while its traffic
      # already rides a TLS leg double-wraps: pointing such a client at the
      # companion tunnel (a verbatim byte relay that expects PLAIN
      # forward-proxy bytes) relays its ClientHello straight into the
      # established leg. Parsing that as H1 answered the handshake with a
      # plaintext 400, which the peer can only report as
      # `{:unsupported_record_type, 72}` — the "H" of "HTTP/1.1".
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)

      client_hello =
        <<0x16, 0x03, 0x03, 0x00, 0x2A, 0x01, 0x00, 0x00, 0x26, 0x03, 0x03>> <>
          :crypto.strong_rand_bytes(32)

      :ok = :ssl.send(sock, client_hello)

      assert {:error, :closed} = :ssl.recv(sock, 0, 5_000),
             "an inner TLS handshake must be refused by closing, never with an HTTP answer"

      :ssl.close(sock)
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────

  defp connect_response(sock, authority, extra_headers \\ "") do
    request = "CONNECT #{authority} HTTP/1.1\r\nHost: #{authority}\r\n#{extra_headers}\r\n"

    with :ok <- :ssl.send(sock, request),
         {:ok, bytes} <- :ssl.recv(sock, 0, 5_000) do
      bytes
    else
      {:error, reason} -> flunk("CONNECT exchange failed: #{inspect(reason)}")
    end
  end

  # A bare listening socket is all a tunnel dial needs — these tests assert
  # on the CONNECT response, never on upstream traffic.
  defp listening_port! do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    port
  end

  # register_cert! comes from ReactiveProxy.SecureIngressTestHelpers.

  defp set_max_connections!(tenant, max) do
    updated =
      tenant
      |> Ash.Changeset.for_update(:update, %{max_concurrent_connections: max})
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(updated.id, updated)
    updated
  end

  defp without_ssrf_allowlist(fun) do
    previous = Application.get_env(:reactive_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:reactive_proxy, :ssrf_connect_allowlist, [])

    try do
      fun.()
    after
      Application.put_env(:reactive_proxy, :ssrf_connect_allowlist, previous)
    end
  end
end
