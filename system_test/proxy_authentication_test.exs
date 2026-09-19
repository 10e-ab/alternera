# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProxyAuthenticationTest do
  @moduledoc """
  System tests for proxy authentication mechanisms.

  Tests verify:
  - IP-based authentication works from authorized IPs
  - IP-based authentication rejects unauthorized IPs
  - Basic authentication works with valid credentials
  - Basic authentication rejects invalid credentials
  - Combined IP + Basic authentication works correctly
  - Disabled users are rejected
  - Disabled tenants are rejected
  - Edge cases like malformed auth headers

  Prerequisites:
  - Proxy server running on port 8888
  - System test tenants configured (run system_test/setup_tenants.exs)
  - Loopback aliases: sudo ifconfig lo0 alias 127.0.0.3 up && sudo ifconfig lo0 alias 127.0.0.5 up

  Run with: elixir system_test/proxy_authentication_test.exs
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Accounts.{ProxyIpAddress, ProxyUser, Tenant}
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  setup_all do
    # Start the resource tracker (handle already started)
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  # Helper to make a raw TCP request through the proxy
  # This allows testing auth failures without Mint's connection handling
  defp make_raw_proxy_request(opts) do
    url = Keyword.fetch!(opts, :to)
    method = Keyword.get(opts, :method, :get) |> to_string() |> String.upcase()
    auth = Keyword.get(opts, :auth)
    headers = Keyword.get(opts, :headers, [])
    from_ip = Keyword.get(opts, :from_ip, {127, 0, 0, 3})
    timeout = Keyword.get(opts, :timeout, 5000)

    uri = URI.parse(url)
    host = uri.host
    port = uri.port || 80
    _path = (uri.path || "/") <> if(uri.query, do: "?#{uri.query}", else: "")

    # Build request string
    request_line = "#{method} #{url} HTTP/1.1\r\n"
    host_header = "Host: #{host}:#{port}\r\n"

    auth_header =
      if auth do
        "Proxy-Authorization: #{auth}\r\n"
      else
        ""
      end

    extra_headers = Enum.map_join(headers, fn {k, v} -> "#{k}: #{v}\r\n" end)

    request =
      request_line <>
        host_header <>
        auth_header <>
        extra_headers <>
        "Connection: close\r\n" <>
        "\r\n"

    local_ip = if is_tuple(from_ip), do: from_ip, else: parse_ip(from_ip)

    case :gen_tcp.connect(String.to_charlist(@proxy_host), @proxy_port, [
           :binary,
           active: false,
           ip: local_ip
         ]) do
      {:ok, socket} ->
        :ok = :gen_tcp.send(socket, request)

        response = receive_response(socket, [], timeout)
        :gen_tcp.close(socket)

        parse_http_response(response)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp receive_response(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        receive_response(socket, [data | acc], timeout)

      {:error, :closed} ->
        acc |> Enum.reverse() |> IO.iodata_to_binary()

      {:error, :timeout} ->
        acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp parse_http_response(response) do
    case String.split(response, "\r\n\r\n", parts: 2) do
      [header_section, body] ->
        [status_line | _header_lines] = String.split(header_section, "\r\n")
        [_, status_code, _status_text] = String.split(status_line, " ", parts: 3)
        {String.to_integer(status_code), body}

      [header_section] ->
        [status_line | _] = String.split(header_section, "\r\n")

        case String.split(status_line, " ", parts: 3) do
          [_, status_code, _status_text] ->
            {String.to_integer(status_code), ""}

          _ ->
            {:error, :invalid_response}
        end
    end
  end

  defp parse_ip(ip_string) when is_binary(ip_string) do
    {:ok, ip} = :inet.parse_address(String.to_charlist(ip_string))
    ip
  end

  defp build_basic_auth(username, password) do
    credentials = Base.encode64("#{username}:#{password}")
    "Basic #{credentials}"
  end

  describe "IP-based authentication from 127.0.0.3" do
    # Subject is the seeded ip-mode identity (source-IP auth / seeded proxy user)
    @describetag :requires_ip_auth
    test "allows requests from authorized IP addresses", %{tenant: tenant} do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      # Request from 127.0.0.3 (authorized for system test tenant)
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      # Verify exchange was recorded with correct tenant
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.tenant_id == tenant.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    @tag :requires_loopback_alias_127_0_0_99
    test "rejects requests from unauthorized IP addresses without Basic auth" do
      # Request from 127.0.0.99 (not authorized for any tenant)
      # Should return 407 Proxy Authentication Required
      # NOTE: Requires `sudo ifconfig lo0 alias 127.0.0.99 up` to run
      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/test",
          from_ip: {127, 0, 0, 99}
        )

      assert status == 407
    end
  end

  describe "IP-based authentication from different loopback addresses" do
    # Subject is the seeded ip-mode identity (source-IP auth / seeded proxy user)
    @describetag :requires_ip_auth
    @describetag :requires_loopback_aliases

    test "allows request from secondary system test IP (127.0.0.5)" do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK from tenant 2")
        end
      )

      # Request from 127.0.0.5 (authorized for system test 2 tenant)
      tenant2 = SystemTestHelper.get_system_test_tenant_2()

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 5}
        )

      assert response.status == 200

      # Verify exchange was recorded with correct tenant (tenant 2)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id)
      assert exchange != nil
      assert exchange.tenant_id == tenant2.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "different loopback IPs map to different tenants", %{tenant: tenant1} do
      TestServer.add("/test1",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      TestServer.add("/test2",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      tenant2 = SystemTestHelper.get_system_test_tenant_2()

      # Make request from tenant 1's IP
      {_response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test1"),
          from_ip: {127, 0, 0, 3}
        )

      # Make request from tenant 2's IP
      {_response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test2"),
          from_ip: {127, 0, 0, 5}
        )

      # Verify requests were recorded to different tenants
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)

      assert exchange1 != nil
      assert exchange2 != nil
      assert exchange1.tenant_id == tenant1.id
      assert exchange2.tenant_id == tenant2.id
      assert exchange1.tenant_id != exchange2.tenant_id
    end
  end

  describe "Basic authentication" do
    @describetag :requires_loopback_alias_127_0_0_99

    test "rejects requests with invalid Basic auth credentials" do
      # Try to authenticate with wrong credentials
      # NOTE: Requires `sudo ifconfig lo0 alias 127.0.0.99 up` to run
      invalid_auth = build_basic_auth("wrong_user", "wrong_password")

      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/test",
          auth: invalid_auth,
          from_ip: {127, 0, 0, 99}
        )

      # Should return 407 because credentials are invalid
      assert status == 407
    end

    test "rejects requests without auth from unauthorized IP" do
      # NOTE: Requires `sudo ifconfig lo0 alias 127.0.0.99 up` to run
      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/test",
          from_ip: {127, 0, 0, 99}
        )

      # Should return 407 (auth failed)
      assert status == 407
    end
  end

  describe "Edge cases and error handling" do
    @describetag :requires_loopback_alias_127_0_0_99

    test "handles malformed Basic auth header gracefully" do
      # Send a malformed Basic auth header (not base64 encoded)
      # NOTE: Requires `sudo ifconfig lo0 alias 127.0.0.99 up` to run
      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/test",
          auth: "Basic not-valid-base64!!!",
          from_ip: {127, 0, 0, 99}
        )

      assert status == 407
    end

    test "handles empty Basic auth credentials" do
      # Empty username and password
      # NOTE: Requires `sudo ifconfig lo0 alias 127.0.0.99 up` to run
      empty_auth = build_basic_auth("", "")

      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/test",
          auth: empty_auth,
          from_ip: {127, 0, 0, 99}
        )

      assert status == 407
    end

    test "handles auth header with wrong scheme" do
      # Use Bearer instead of Basic
      # NOTE: Requires `sudo ifconfig lo0 alias 127.0.0.99 up` to run
      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/test",
          auth: "Bearer some-token-here",
          from_ip: {127, 0, 0, 99}
        )

      assert status == 407
    end

    test "handles auth header without credentials" do
      # Just "Basic" without encoded credentials
      # NOTE: Requires `sudo ifconfig lo0 alias 127.0.0.99 up` to run
      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/test",
          auth: "Basic",
          from_ip: {127, 0, 0, 99}
        )

      assert status == 407
    end
  end

  describe "Multiple concurrent authentications" do
    # Subject is the seeded ip-mode identity (source-IP auth / seeded proxy user)
    @describetag :requires_ip_auth
    test "handles concurrent requests from different IPs", %{tenant: tenant1} do
      # Add 6 routes for 6 requests (2 IPs * 3 requests each)
      # TestServer consumes routes after use
      for _ <- 1..6 do
        TestServer.add("/concurrent",
          to: fn conn ->
            # Add small delay to simulate work
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      tenant2 = SystemTestHelper.get_system_test_tenant_2()

      # Get URL before spawning tasks (TestServer uses process-local storage)
      url = TestServer.url("/concurrent")

      # Make concurrent requests from different IPs
      tasks =
        for {ip, tenant} <- [{{127, 0, 0, 3}, tenant1}, {{127, 0, 0, 5}, tenant2}],
            _ <- 1..3 do
          Task.async(fn ->
            {response, test_id} =
              SystemTestHelper.make_proxy_request(
                to: url,
                from_ip: ip
              )

            {response.status, test_id, tenant.id}
          end)
        end

      results = Task.await_many(tasks, 10_000)

      # All requests should succeed
      for {status, _test_id, _tenant_id} <- results do
        assert status == 200
      end

      # Verify exchanges were recorded to correct tenants
      Process.sleep(500)

      for {_status, test_id, expected_tenant_id} <- results do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(expected_tenant_id, test_id)
        assert exchange != nil
        assert exchange.tenant_id == expected_tenant_id
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end
    end
  end

  describe "Authentication caching" do
    # Subject is the seeded ip-mode identity (source-IP auth / seeded proxy user)
    @describetag :requires_ip_auth
    test "caches valid IP authentication for performance", %{tenant: _tenant} do
      # Add 5 routes for 5 requests (TestServer consumes routes after use)
      for _ <- 1..5 do
        TestServer.add("/cached",
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Make multiple requests - should all succeed and use cached auth
      for _ <- 1..5 do
        {response, _test_id} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/cached"),
            from_ip: {127, 0, 0, 3}
          )

        assert response.status == 200
      end
    end
  end

  describe "Proxy user state" do
    # Subject is the seeded ip-mode identity (source-IP auth / seeded proxy user)
    @describetag :requires_ip_auth
    test "active proxy user can authenticate", %{tenant: tenant} do
      # The pre-configured proxy user should be active
      proxy_user = SystemTestHelper.get_system_test_proxy_user()
      assert proxy_user.active == true

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.proxy_user_id == proxy_user.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end

  describe "Tenant state" do
    # Subject is the seeded ip-mode identity (source-IP auth / seeded proxy user)
    @describetag :requires_ip_auth
    test "enabled tenant can process requests", %{tenant: tenant} do
      # Verify tenant is not disabled
      assert tenant.disabled == false

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end

  describe "Disabled tenant" do
    # Uses an EPHEMERAL tenant + basic-auth user from 127.0.0.99 (an IP no
    # seeded identity claims — from 127.0.0.3 the seeded IP auth would win
    # over basic and authenticate as the wrong tenant). Deliberately NOT the
    # seeded System Test tenant: a crashed run must not leave it disabled
    # (the 2026-08-22 dirty-state incident).
    @describetag :requires_loopback_alias_127_0_0_99
    test "a disabled tenant's proxy users are refused; re-enable restores them" do
      tenant = SystemTestHelper.create_test_tenant("disabled_check")
      # Nothing in this file runs the ResourceTracker sweep, so delete the
      # ephemeral tenant here — on failure too, whatever state it is in.
      on_exit(fn -> SystemTestHelper.cleanup_test_tenant(tenant) end)

      %{credentials: credentials} = SystemTestHelper.create_test_proxy_user(tenant)

      # The other describes in this file send failing auth attempts from
      # 127.0.0.99, and test order is seed-randomized — clear the per-IP
      # failed-auth blocks so this test's first request isn't refused by
      # the AuthRateLimiter instead of evaluated on its credentials.
      #
      # Clear the IP directly: `reset_rate_limit_counters/1` used to wipe the
      # AuthRateLimiter as a side effect, but that was an installation-wide
      # reset of every IP's block reachable from any tenant-scoped key, and it
      # was removed with the other /api/system hardening. This endpoint is
      # per-IP and lives behind `test_mode_enabled`.
      SystemTestHelper.clear_auth_rate_limit("127.0.0.99")
      SystemTestHelper.reset_rate_limit_counters(tenant.id)

      TestServer.add("/tenant-enabled",
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      # Enabled: the credential authenticates and the request is served.
      {status, _body} =
        make_raw_proxy_request(
          to: TestServer.url("/tenant-enabled"),
          auth: credentials,
          from_ip: {127, 0, 0, 99}
        )

      assert status == 200

      # Disable committed from THIS node — the proxy node never sees the
      # write-hook invalidation, so this exercises the per-request DB
      # re-check on its cached basic-auth entry (the cross-node path).
      # The updated record must be threaded into the re-enable below:
      # updating the stale pre-disable struct with disabled: false is a
      # no-change no-op that Ash never writes.
      {:ok, disabled_tenant} =
        Tenant.update(tenant, %{disabled: true}, authorize?: false)

      {status, _body} =
        make_raw_proxy_request(
          to: "http://example.com/tenant-disabled",
          auth: credentials,
          from_ip: {127, 0, 0, 99}
        )

      assert status == 407

      # Re-enable: the same credential works again (nothing latched).
      {:ok, _} =
        Tenant.update(disabled_tenant, %{disabled: false}, authorize?: false)

      TestServer.add("/tenant-reenabled",
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {status, _body} =
        make_raw_proxy_request(
          to: TestServer.url("/tenant-reenabled"),
          auth: credentials,
          from_ip: {127, 0, 0, 99}
        )

      assert status == 200
    end
  end

  describe "IP allowlist row added mid-run" do
    # An allowlist row written from THIS node is invisible to the proxy's IP
    # cache until something tells it to reload — `add_test_ip_address/2` calls
    # the test API's IP-cache reset for exactly that, and the entry it asks for
    # is built by the proxy from the committed row. Until 2026-09-17 the API
    # assembled the entry itself, four fields short of what `Authenticator`
    # stores, and every lookup for the seeded address crashed with a
    # CaseClauseError instead of authenticating.
    #
    # Ephemeral tenant on 127.0.0.99 (no seeded identity claims that address),
    # so a crashed run cannot leave a seeded tenant holding an extra address.
    @describetag :requires_loopback_alias_127_0_0_99
    test "a freshly allowlisted address authenticates as its proxy user" do
      tenant = SystemTestHelper.create_test_tenant("ip_seed_check")

      on_exit(fn ->
        SystemTestHelper.cleanup_test_tenant(tenant)
        # The row is gone but the proxy's entry for it would survive the cache
        # TTL (5 minutes), and the rest of this file expects 127.0.0.99 to
        # authenticate nothing.
        SystemTestHelper.force_clear_ip_cache()
      end)

      %{proxy_user: proxy_user} =
        SystemTestHelper.create_test_proxy_user(tenant, auth_methods: [:ip])

      # Other describes here send failing auth attempts from 127.0.0.99 and
      # test order is seed-randomized: clear that address's block so this
      # request is evaluated on its allowlist entry.
      :ok = SystemTestHelper.clear_auth_rate_limit("127.0.0.99")

      SystemTestHelper.add_test_ip_address(proxy_user, "127.0.0.99")

      TestServer.add("/ip-seeded",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {status, _body} =
        make_raw_proxy_request(
          to: TestServer.url("/ip-seeded"),
          from_ip: {127, 0, 0, 99}
        )

      assert status == 200
    end
  end

  describe "Proxy user associated with exchange" do
    # Subject is the seeded ip-mode identity (source-IP auth / seeded proxy user)
    @describetag :requires_ip_auth
    test "exchanges record the authenticated proxy user", %{tenant: tenant} do
      proxy_user = SystemTestHelper.get_system_test_proxy_user()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.proxy_user_id == proxy_user.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
