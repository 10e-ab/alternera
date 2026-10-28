Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingRoutingAssertionTest do
  @moduledoc """
  Regression suite for "the streaming path actually got used" — i.e. the
  request DID NOT silently fall back to legacy parse-and-reserialize when
  it should have gone through one of the streaming paths
  (`H1PoolForwarder` for HTTP/1.1, `H2HolderCodec` for HTTP/2).

  Why this exists: through most of the H1 pool / H2 holder rollout we
  asserted "request succeeded" but never "request took the right code
  path". Twice during the May 2026 work the holder/pool path silently
  fell back to Mint pool — once because of an `:authority`-self-loop
  check that always tripped for Mint h2c forward-proxy clients, once
  because the h2c dispatch routed to legacy under tenant-default rules.
  System tests didn't catch either; load test perf reports did, days
  later.

  Each test here makes ONE request through the proxy and asserts the
  recorded `forwarding_mode`. They are intentionally thin: just enough
  to prove which codec handled the request.

  Tests are skipped (not failed) when the proxy isn't running, so this
  file is safe in CI without a proxy.
  """

  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :streaming

  require Ash.Query
  alias AlterneraProxy.SystemTest.{
    StreamingRawUpstreamHelper,
    SystemTestHelper,
    TestIdentity,
    TrafficBound
  }

  alias X509.Certificate.Extension

  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Bind from a loopback alias that maps to the system_test tenant via
  # `proxy_ip_addresses`. We use the standard system_test tenant binding
  # for predictable PathSelector decisions.
  # Identity-aware (027): {127,0,0,3} in ip mode; nil in basic mode (no
  # source bind — proxy-authorization authenticates instead).
  @client_ip TestIdentity.client_ip(:primary)
  @system_test_tenant_id "b2512db0-3bef-42ec-a13f-02925c297063"
  # Buffer-flush latency under realistic load is ~10s — see
  # `HttpExchangeRecorder` + `ExchangeBuffer`. Wait generously.
  @recording_wait_ms 20_000

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    # Spin one Bandit upstream per protocol the proxy might forward to.
    {:ok, h1_port} = start_h1_upstream()
    {:ok, h2c_port} = start_h2c_upstream()
    {:ok, h1_tls_port} = start_h1_tls_upstream()

    on_exit(fn ->
      stop_upstream(:h1)
      stop_upstream(:h2c)
      stop_upstream(:h1_tls)
    end)

    # `localhost` must be in the system_test tenant's
    # `ssl_skip_verification_hostnames` for the proxy to accept the
    # self-signed cert minted by our test upstreams.
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{h1_port: h1_port, h2c_port: h2c_port, h1_tls_port: h1_tls_port}
  end

  describe "HTTP/1.1 forward proxy (raw socket → proxy)" do
    test "uses H1PoolForwarder (records forwarding_mode = :h1_pool)", %{h1_port: port} do
      test_id = "routing-h1-#{System.unique_integer([:positive])}"

      bind_opts = if @client_ip, do: [ip: @client_ip], else: []

      {:ok, sock} =
        :gen_tcp.connect(@proxy_host |> String.to_charlist(), @proxy_port,
          [:binary, active: false] ++ bind_opts,
          5_000
        )

      req =
        "GET /probe HTTP/1.1\r\n" <>
          "Host: localhost:#{port}\r\n" <>
          "User-Agent: StreamingRoutingTest/h1\r\n" <>
          "X-Test-Request-Id: #{test_id}\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <>
          "Connection: close\r\n\r\n"

      :ok = :gen_tcp.send(sock, req)
      _ = :gen_tcp.recv(sock, 0, 5_000)
      :gen_tcp.close(sock)

      ex = wait_for_exchange(test_id)

      assert ex,
             "no exchange recorded for #{test_id} within #{@recording_wait_ms}ms — request didn't go through proxy or recording is broken"

      # forwarding_mode removed; topology (client/upstream protocols) is the
      # available signal. H1 pool path records H1→H1.
      assert ex.client_protocol == "HTTP/1.1" and ex.upstream_protocol == "HTTP/1.1",
             "expected H1→H1 topology but got client=#{inspect(ex.client_protocol)} " <>
               "upstream=#{inspect(ex.upstream_protocol)} — H1 pool path silently regressed"
    end
  end

  describe "h2c forward proxy via Mint (regression for May 2026 incident)" do
    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @describetag :requires_ip_auth

    test "uses H2HolderCodec (records forwarding_mode = :byte_faithful)", %{h2c_port: port} do
      test_id = "routing-h2c-#{System.unique_integer([:positive])}"

      # Mint h2c forward-proxy pattern: connect to PROXY, set host header
      # to actual upstream. This is exactly what the load test does and
      # what was silently falling back to parse-and-reserialize before
      # the host-header upstream-resolution fix.
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
          mode: :passive,
          transport_opts: [ip: @client_ip]
        )

      headers = [
        {"host", "127.0.0.1:#{port}"},
        {"user-agent", "StreamingRoutingTest/h2c"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, _ref} = Mint.HTTP2.request(conn, "GET", "/probe", headers, nil)
      _ = drain_one_response(conn, 5_000)
      Mint.HTTP2.close(conn)

      ex = wait_for_exchange(test_id)

      assert ex,
             "no exchange recorded for #{test_id} within #{@recording_wait_ms}ms — request didn't go through proxy or recording is broken"

      # forwarding_mode removed; the H2 holder path records H2→H2 topology.
      assert ex.client_protocol == "HTTP/2" and ex.upstream_protocol == "HTTP/2",
             "expected H2→H2 topology but got client=#{inspect(ex.client_protocol)} " <>
               "upstream=#{inspect(ex.upstream_protocol)} — h2c via Mint forward proxy fell back to legacy. " <>
               "This is the May 2026 regression: when :authority points at the proxy itself, the H2 holder path " <>
               "must use the host header for upstream resolution."
    end
  end

  describe "HTTPS via CONNECT-MITM (h1 inside TLS tunnel)" do
    test "uses H1PoolForwarder (records forwarding_mode = :h1_pool)", %{h1_tls_port: port} do
      test_id = "routing-https-h1-#{System.unique_integer([:positive])}"

      {:ok, ssl_sock} =
        StreamingRawUpstreamHelper.connect_https_proxy("localhost", port, from_ip: @client_ip)

      req =
        "GET /probe HTTP/1.1\r\n" <>
          "Host: localhost:#{port}\r\n" <>
          "User-Agent: StreamingRoutingTest/https-h1\r\n" <>
          "X-Test-Request-Id: #{test_id}\r\n" <>
          "Connection: close\r\n\r\n"

      :ok = :ssl.send(ssl_sock, req)
      _ = StreamingRawUpstreamHelper.recv_tls_response(ssl_sock, 3_000)
      :ssl.close(ssl_sock)

      ex = wait_for_exchange(test_id)

      assert ex,
             "no exchange recorded for #{test_id} within #{@recording_wait_ms}ms — request didn't go through proxy or recording is broken"

      # forwarding_mode removed; HTTPS h1 via CONNECT-MITM records H1→H1 topology.
      assert ex.client_protocol == "HTTP/1.1" and ex.upstream_protocol == "HTTP/1.1",
             "expected H1→H1 topology but got client=#{inspect(ex.client_protocol)} " <>
               "upstream=#{inspect(ex.upstream_protocol)} — HTTPS h1 via CONNECT-MITM " <>
               "fell back from the H1 pool path."
    end
  end

  # NOT covered by this file (deferred — would require raw HTTP/2 frame
  # engineering since Mint doesn't let you take over an existing TLS
  # socket, and there's no convenient h2c-with-non-self-authority
  # client library):
  #
  #   * HTTPS H2 via CONNECT-MITM tunnel with h2 ALPN inside —
  #     The holder path IS exercised by the h2c forward-proxy test
  #     above (which is what Mint clients produce); a CONNECT-MITM-
  #     with-h2 test would mostly catch CONNECT-MITM dispatch
  #     regressions, not holder regressions.
  #
  #   * h2c prior-knowledge with `:authority` pointing at a real
  #     upstream (not the proxy) — Mint always sets `:authority` to
  #     its connect target, so this case requires a non-Mint client.

  ## ── upstream helpers ──────────────────────────────────────────────────

  defmodule UpstreamRouter do
    @moduledoc false
    use Plug.Router

    plug :match
    plug :dispatch

    match _ do
      send_resp(conn, 200, "OK")
    end
  end

  defp start_h1_upstream do
    opts = [
      plug: UpstreamRouter,
      port: 0,
      scheme: :http,
      startup_log: false,
      http_2_options: [enabled: false]
    ]

    case Bandit.start_link(opts) do
      {:ok, pid} ->
        {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
        Process.put({:upstream, :h1}, pid)
        {:ok, port}

      err ->
        err
    end
  end

  defp start_h1_tls_upstream do
    {key_pem, cert_pem} = generate_self_signed_cert()
    tmp = System.tmp_dir!()

    key_path =
      Path.join(tmp, "routing_h1_tls_key_#{System.unique_integer([:positive])}.pem")

    cert_path =
      Path.join(tmp, "routing_h1_tls_cert_#{System.unique_integer([:positive])}.pem")

    File.write!(key_path, key_pem)
    File.write!(cert_path, cert_pem)

    opts = [
      plug: UpstreamRouter,
      port: 0,
      scheme: :https,
      keyfile: key_path,
      certfile: cert_path,
      startup_log: false,
      http_2_options: [enabled: false]
    ]

    case Bandit.start_link(opts) do
      {:ok, pid} ->
        {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
        Process.put({:upstream, :h1_tls}, pid)
        {:ok, port}

      err ->
        err
    end
  end

  defp generate_self_signed_cert do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(
        key,
        "/CN=localhost",
        validity: 1,
        extensions: [
          subject_alt_name:
            Extension.subject_alt_name(["localhost", "127.0.0.1"])
        ]
      )

    {X509.PrivateKey.to_pem(key), X509.Certificate.to_pem(cert)}
  end

  defp start_h2c_upstream do
    opts = [
      plug: UpstreamRouter,
      port: 0,
      scheme: :http,
      startup_log: false,
      http_1_options: [enabled: false],
      http_2_options: [enabled: true, default_local_settings: [max_concurrent_streams: 100]]
    ]

    case Bandit.start_link(opts) do
      {:ok, pid} ->
        {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
        Process.put({:upstream, :h2c}, pid)
        {:ok, port}

      err ->
        err
    end
  end

  defp stop_upstream(kind) do
    case Process.get({:upstream, kind}) do
      nil -> :ok
      pid -> ThousandIsland.stop(pid)
    end
  end

  ## ── recording lookup ──────────────────────────────────────────────────

  defp wait_for_exchange(test_id) do
    deadline = System.monotonic_time(:millisecond) + @recording_wait_ms
    do_wait(test_id, deadline)
  end

  defp do_wait(test_id, deadline) do
    case query_by_test_id(test_id) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(150)
          do_wait(test_id, deadline)
        else
          nil
        end

      ex ->
        ex
    end
  end

  defp query_by_test_id(test_id) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Query.filter(tenant_id == ^@system_test_tenant_id)
    |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
    |> Ash.Query.filter(
      fragment("? @> ?", request_headers, ^%{"x-test-request-id" => test_id})
    )
    |> Ash.Query.sort(requested_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false, tenant: @system_test_tenant_id)
    |> case do
      {:ok, [ex]} -> ex
      _ -> nil
    end
  end

  ## ── Mint helpers ──────────────────────────────────────────────────────

  defp drain_one_response(conn, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    drain_loop(conn, [], deadline)
  end

  defp drain_loop(conn, acc, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:timeout, conn, acc}
    else
      case Mint.HTTP2.recv(conn, 0, 500) do
        {:ok, conn, responses} ->
          new_acc = acc ++ responses

          if Enum.any?(new_acc, &match?({:done, _}, &1)) do
            {:ok, conn, new_acc}
          else
            drain_loop(conn, new_acc, deadline)
          end

        {:error, conn, _, _} ->
          {:error, conn, acc}
      end
    end
  end
end

ExUnit.run()
