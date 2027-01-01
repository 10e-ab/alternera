defmodule Alternera.Integration.SecureIngressConnectGuardsTest do
  @moduledoc """
  Regression cover for the guards CONNECT-over-TLS must share with the plain
  CONNECT front door. The TLS leg was originally written as a parallel path
  and independently lost all of them:

    * SSRF target validation on passthrough tunnels (`Connect.dial_passthrough/3`)
    * the `AuthRateLimiter` brute-force ceiling on 407s
    * tenant connection-quota enforcement (503, not "ignore and tunnel")
    * bracketed IPv6 authorities (`CONNECT [::1]:443`)

  Every refusal asserts the SPECIFIC status it should get, because the
  failure mode being guarded against is a DIFFERENT refusal (or none at
  all) that would otherwise look equally "closed".
  """

  use Alternera.DataCase, async: false

  import Alternera.SecureIngressTestHelpers
  import Alternera.TestHelpers

  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.Proxy.ConnectionBuffer
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.SettingsCache
  alias Alternera.SSL.ProxyClientCertStore
  alias Alternera.Test.MtlsFixtures

  alias Alternera.TrafficRepo

  @moduletag :integration
  @moduletag :secure_ingress
  # The refusal tests below assert on inbound_connections rows, which
  # ConnectionRecorder writes from spawned processes via TrafficRepo.
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)
    AuthRateLimiter.clear_all()

    tenant = create_tenant()

    # Every CONNECT below must be a PASSTHROUGH tunnel: the SSRF allowlist is
    # enforced inside the blind dial (`Connect.dial_passthrough/3`), and an
    # intercepted tunnel is judged at the per-request dial instead (see
    # secure_ingress_interception_test). A fresh tenant has no CA under the
    # SQL sandbox, which ALSO yields passthrough — but only by accident, so
    # pin it explicitly rather than let a future CA fixture flip these
    # refusals into 200s.
    tenant =
      set_tenant!(tenant, %{
        ignored_hosts: ["127.0.0.1", "169.254.169.254", "::1", "localhost"]
      })

    client =
      create_client(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

    password = client.__metadata__[:plaintext_password]
    register_cert!(tenant, client)
    :ok = ProxyClientCertStore.refresh()

    %{port: port} = start_forward_proxy!()

    on_exit(fn -> AuthRateLimiter.clear_all() end)

    %{
      port: port,
      target_port: listening_port!(),
      tenant: tenant,
      client: client,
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

  describe "inbound recording on refused CONNECTs" do
    test "a refused CONNECT closes the connection's inbound row", ctx do
      # A cert-authenticated connection has its inbound_connections row
      # INSERTED at handshake time (the certificate names the tenant), so a
      # refusal that only closes the socket leaves the row with a NULL
      # disconnected_at — reported as an open connection forever, and the
      # client can mint one per attempt. The plain leg records the same
      # refusal as :ssrf_blocked; this leg has to as well.
      without_ssrf_allowlist(fn ->
        assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)
        assert connect_response(sock, "169.254.169.254:80") =~ "HTTP/1.1 403"
        :ssl.close(sock)
      end)

      assert {disconnected_at, close_reason} = await_inbound_close(ctx.tenant.id)

      refute is_nil(disconnected_at),
             "the refused CONNECT left its inbound row open — it will show as a live " <>
               "connection forever, and every retry adds another"

      assert close_reason == "ssrf_blocked",
             "the close must say WHY, matching the plain leg's :ssrf_blocked; got: " <>
               inspect(close_reason)

      # The row is opened at handshake, before the CONNECT names its target;
      # the close carries the target, which the monitor's note names.
      assert [["169.254.169.254", 80]] = inbound_target(ctx.tenant.id)

      # And the refusal is an exchange of its own, as on the plain leg: the
      # body the client got, and the reason the monitor's note keys on.
      assert_eventually(fn ->
        assert [[403, "proxy_refused", "refused_address", "Access denied\n"]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "https://169.254.169.254:80",
                   "status_code, termination, termination_reason, response_text_body"
                 )
      end)
    end

    test "a refused CONNECT on the plain leg records the same exchange", ctx do
      auth = basic_auth_header(ctx.client.username, ctx.password)

      without_ssrf_allowlist(fn ->
        sock = tcp_connect!(ctx.port)

        :ok =
          :gen_tcp.send(
            sock,
            "CONNECT 169.254.169.254:80 HTTP/1.1\r\nHost: 169.254.169.254:80\r\n" <>
              auth <> "\r\n\r\n"
          )

        assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
        assert response =~ "HTTP/1.1 403"
        :gen_tcp.close(sock)
      end)

      assert_eventually(fn ->
        assert [[403, "proxy_refused", "refused_address", "Access denied\n"]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "https://169.254.169.254:80",
                   "status_code, termination, termination_reason, response_text_body"
                 )
      end)
    end
  end

  describe "a full connection buffer while the recording database is away" do
    setup ctx do
      previous = Application.get_env(:alternera, :connection_buffer, [])
      Alternera.RecordingBuffers.suspend()
      # The test configuration runs without this buffer. Only its first pass
      # drains it, before the rows below are put in place.
      start_supervised!({ConnectionBuffer, flush_interval_ms: 60_000})
      {:ok, _} = ConnectionBuffer.flush()
      :ets.delete_all_objects(:recording_outage_shed)
      marks = Keyword.merge(previous, high_water_rows: 3, low_water_rows: 1)
      Application.put_env(:alternera, :connection_buffer, marks)

      fillers = for n <- 1..4, do: {{:filler, n}, :inbound, %{}, "filler", 0}
      :ets.insert(:connection_buffer, fillers)

      on_exit(fn ->
        for {id, _, _, _, _} <- fillers, do: :ets.delete(:connection_buffer, id)
        Application.put_env(:alternera, :connection_buffer, previous)
        :ets.delete_all_objects(:recording_outage_shed)
        RecordingOutage.database_up()
      end)

      %{tenant_id: ctx.tenant.id}
    end

    defp in_outage(tenant, policy) do
      tenant =
        tenant
        |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: policy},
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      RecordingOutage.database_down(%RuntimeError{message: "away"})
    end

    test "a refusing tenant's tunnels are answered 503 on both legs", ctx do
      in_outage(ctx.tenant, :refuse)
      authority = "127.0.0.1:#{ctx.target_port}"

      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)
      response = connect_response(sock, authority)
      assert response =~ "HTTP/1.1 503"
      assert response =~ "Retry-After"
      :ssl.close(sock)

      auth = basic_auth_header(ctx.client.username, ctx.password)
      {:ok, plain} = :gen_tcp.connect(~c"127.0.0.1", ctx.port, [:binary, active: false])

      :ok =
        :gen_tcp.send(
          plain,
          "CONNECT #{authority} HTTP/1.1\r\nHost: #{authority}\r\n#{auth}\r\n\r\n"
        )

      assert {:ok, "HTTP/1.1 503" <> _} = :gen_tcp.recv(plain, 0, 5_000)
      :gen_tcp.close(plain)

      assert %{{ctx.tenant_id, :refused} => 2, {ctx.tenant_id, :connections} => 1} ==
               RecordingOutage.shed_counts()
    end

    test "a shed TLS connection is counted once, whatever it then asks for", ctx do
      in_outage(ctx.tenant, :pass)
      upstream = start_plain_upstream!("shed-once")

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      assert request!(sock, absolute_get(upstream.port, "/shed")) =~ "HTTP/1.1 200"
      :ssl.close(sock)

      assert RecordingOutage.shed_counts() == %{{ctx.tenant_id, :connections} => 1}
    end
  end

  describe "recording a CONNECT whose dial fails" do
    test "a refused upstream answers 502 and still closes its inbound row", ctx do
      # The plain leg records an http_exchange for an unreachable CONNECT
      # target; this leg answered 502 and recorded nothing, so tunnel
      # failures behind the companion relay left no trace. The recording call
      # that closed that gap runs BETWEEN the 502 and the socket close, so a
      # raise inside it (the first attempt passed a request_data map with no
      # :body, which `broadcast_request/5` reads directly) kills the handler
      # and leaves the row open forever. Asserting the close pins both.
      refused_port = refused_port!()

      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client)

      assert connect_response(sock, "127.0.0.1:#{refused_port}") =~ "HTTP/1.1 502",
             "an unreachable CONNECT target must answer 502"

      :ssl.close(sock)

      assert {disconnected_at, close_reason} = await_inbound_close(ctx.tenant.id)

      refute is_nil(disconnected_at),
             "the failed dial left its inbound row open — the recording call raised " <>
               "before close_connection/3 could run"

      assert close_reason == "upstream_connection_failed",
             "the close must say WHY the tunnel died; got: #{inspect(close_reason)}"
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
      set_tenant!(ctx.tenant, %{max_concurrent_connections: 1})

      # Fill the tenant's single slot from a process that outlives the
      # request (slots are released when their holder dies).
      holder = spawn(fn -> Process.sleep(60_000) end)
      on_exit(fn -> Process.exit(holder, :kill) end)
      assert :ok = ConnectionAdmission.claim_tenant_slot(ctx.tenant.id, holder)

      # A no-cert connection authenticates per request, so the CONNECT
      # itself is where the slot is claimed — the path that used to discard
      # the quota verdict and tunnel anyway.
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none)

      credentials = Base.encode64("#{ctx.client.username}:#{ctx.password}")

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

  # A port that is guaranteed to refuse: bound to learn the number, then
  # closed before anything dials it.
  defp refused_port! do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  # register_cert! comes from Alternera.SecureIngressTestHelpers.

  # The insert (at handshake) and the close are both written by spawned
  # writers, so poll rather than read once. Returns the newest row's
  # {disconnected_at, close_reason} — `{nil, nil}` if it never closed, which
  # is the failure this exists to catch, so the poll gives up rather than
  # blocking the whole timeout on it.
  defp inbound_target(tenant_id) do
    sql = """
    SELECT target_host, target_port
    FROM inbound_connections
    WHERE tenant_id = $1 AND tls_to_proxy = true
    ORDER BY connected_at DESC
    LIMIT 1
    """

    {:ok, %{rows: rows}} = TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id)])
    rows
  end

  defp exchange_rows(tenant_id, url, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url = $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), url]) do
      {:ok, %{rows: rows}} -> rows
      # A query error reads as "no rows yet", so assert_eventually reports
      # a clean assertion failure.
      {:error, _} -> []
    end
  end

  defp await_inbound_close(tenant_id, attempts \\ 50) do
    sql = """
    SELECT disconnected_at, close_reason
    FROM inbound_connections
    WHERE tenant_id = $1 AND tls_to_proxy = true
    ORDER BY connected_at DESC
    LIMIT 1
    """

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: [[disconnected_at, close_reason]]}} when not is_nil(disconnected_at) ->
        {disconnected_at, close_reason}

      _ when attempts > 0 ->
        Process.sleep(100)
        await_inbound_close(tenant_id, attempts - 1)

      {:ok, %{rows: [[disconnected_at, close_reason]]}} ->
        {disconnected_at, close_reason}

      _ ->
        flunk("no tls_to_proxy inbound_connections row was ever recorded for the connection")
    end
  end
end
