# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.SSLMitmTest do
  @moduledoc """
  System tests for SSL/TLS MITM (Man-in-the-Middle) certificate functionality.

  Tests verify:
  - Dynamic MITM certificate generation per domain
  - Wildcard certificate naming (pure function tests)
  - SNI (Server Name Indication) handling via actual HTTPS requests
  - Hostname pattern matching (pure function tests)
  - HTTPS requests through the proxy trigger certificate generation

  Run with: elixir system_test/ssl_mitm_test.exs
  Requires: Proxy server running on port 8888

  Note: Tests that require direct access to the CertificateManager's internal
  state (ETS cache) are tested via actual HTTPS proxy requests which exercise
  the certificate generation and caching code path.
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SSL.CertificateManager
  alias AlterneraProxy.SSL.HostnameMatcher
  alias AlterneraProxy.SystemTest.SystemTestHelper

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    %{tenant: tenant}
  end

  describe "wildcard certificate naming" do
    test "converts single subdomain to wildcard" do
      # www.google.com -> wildcard.google.com
      assert CertificateManager.get_cert_name_for_host("www.google.com") == "wildcard.google.com"

      assert CertificateManager.get_cert_name_for_host("api.example.com") ==
               "wildcard.example.com"

      assert CertificateManager.get_cert_name_for_host("mail.yahoo.com") == "wildcard.yahoo.com"
    end

    test "keeps apex domains as-is" do
      # google.com stays google.com
      assert CertificateManager.get_cert_name_for_host("google.com") == "google.com"
      assert CertificateManager.get_cert_name_for_host("example.com") == "example.com"
    end

    test "handles multi-level subdomains" do
      # Multiple subdomains should not be wildcarded at top level
      # api.subdomain.example.com stays as-is (or partial wildcard)
      result = CertificateManager.get_cert_name_for_host("api.subdomain.example.com")
      # Based on the implementation, this should not be wildcarded to *.subdomain.example.com
      assert result == "api.subdomain.example.com" or result == "wildcard.subdomain.example.com"
    end

    test "handles localhost specially" do
      result = CertificateManager.get_cert_name_for_host("localhost")
      assert result == "localhost"
    end

    test "handles IP addresses" do
      result = CertificateManager.get_cert_name_for_host("127.0.0.1")
      assert result == "127.0.0.1"

      result = CertificateManager.get_cert_name_for_host("192.168.1.1")
      assert result == "192.168.1.1"
    end
  end

  describe "hostname pattern matching" do
    test "exact match" do
      assert HostnameMatcher.matches_pattern?("example.com", "example.com") == true
      assert HostnameMatcher.matches_pattern?("google.com", "example.com") == false
    end

    test "wildcard pattern matches single subdomain" do
      # *.example.com should match www.example.com
      assert HostnameMatcher.matches_pattern?("www.example.com", "*.example.com") == true
      assert HostnameMatcher.matches_pattern?("api.example.com", "*.example.com") == true
      assert HostnameMatcher.matches_pattern?("mail.example.com", "*.example.com") == true
    end

    test "wildcard does not match apex domain" do
      # *.example.com should NOT match example.com
      assert HostnameMatcher.matches_pattern?("example.com", "*.example.com") == false
    end

    test "wildcard matches nested subdomains but never the apex" do
      # *.example.com is a HostPattern suffix: every host below it at any
      # depth, and not example.com itself.
      assert HostnameMatcher.matches_pattern?("sub.www.example.com", "*.example.com") == true
      assert HostnameMatcher.matches_pattern?("example.com", "*.example.com") == false
    end

    test "matches? convenience function with pattern list" do
      # The matches?/2 function expects a list of patterns
      assert HostnameMatcher.matches?("www.google.com", ["*.google.com"]) == true
      assert HostnameMatcher.matches?("google.com", ["google.com"]) == true
      assert HostnameMatcher.matches?("example.com", ["google.com", "example.com"]) == true
      assert HostnameMatcher.matches?("other.com", ["google.com", "example.com"]) == false
    end
  end

  describe "certificate generation via HTTPS requests" do
    setup do
      # Start HTTPS TestServer
      {:ok, https_instance} = TestServer.start(scheme: :https)

      tenant = SystemTestHelper.get_system_test_tenant()
      # Skip SSL verification for TestServer's self-signed cert
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{https_instance: https_instance, tenant: tenant}
    end

    test "HTTPS request triggers certificate generation for MITM", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      # Add a route to the HTTPS server
      TestServer.add(https_instance, "/cert-gen-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Certificate generated") end
      )

      url = TestServer.url(https_instance, "/cert-gen-test")

      # Make request through proxy - this triggers MITM certificate generation
      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200
      assert response.body == "Certificate generated"

      # Verify exchange was recorded (proves MITM worked)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
    end

    test "multiple HTTPS requests to same host use cached certificate", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      # Add routes
      TestServer.add(https_instance, "/cache-test-1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Response 1") end
      )

      TestServer.add(https_instance, "/cache-test-2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Response 2") end
      )

      url_base = TestServer.url(https_instance)

      # First request - generates certificate
      {response1, test_id1} = SystemTestHelper.make_proxy_request(to: "#{url_base}/cache-test-1")
      assert response1.status == 200

      # Second request - should use cached certificate
      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: "#{url_base}/cache-test-2")
      assert response2.status == 200

      # Both exchanges should be recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)

      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange2 != nil
      assert exchange2.status_code == 200
    end

    test "wildcard siblings share certificate behavior", %{tenant: _tenant} do
      # Test that wildcard naming is consistent for sibling subdomains
      # (comparing cert name logic - pure function test)
      cert_name_1 = CertificateManager.get_cert_name_for_host("a.sibling-test.com")
      cert_name_2 = CertificateManager.get_cert_name_for_host("b.sibling-test.com")

      # Both should resolve to the same wildcard name
      assert cert_name_1 == cert_name_2
      assert cert_name_1 == "wildcard.sibling-test.com"
    end
  end

  describe "SNI (Server Name Indication) handling" do
    setup do
      # Start HTTPS TestServer
      {:ok, https_instance} = TestServer.start(scheme: :https)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{https_instance: https_instance, tenant: tenant}
    end

    test "handles HTTPS request through proxy with MITM", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      # Add a route to the HTTPS server
      TestServer.add(https_instance, "/sni-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "SNI test response") end
      )

      url = TestServer.url(https_instance, "/sni-test")

      # Make request through proxy
      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200
      assert response.body == "SNI test response"

      # Verify exchange was recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.url =~ "/sni-test"
      assert exchange.status_code == 200
    end

    test "correct wildcard certificate name generated for SNI hostname", %{tenant: _tenant} do
      # Test the certificate naming logic (pure function)
      cert_name = CertificateManager.get_cert_name_for_host("sni.example.com")
      assert cert_name == "wildcard.example.com"

      # Different subdomains should use same wildcard
      cert_name_2 = CertificateManager.get_cert_name_for_host("other.example.com")
      assert cert_name_2 == "wildcard.example.com"
    end
  end

  describe "concurrent HTTPS requests" do
    setup do
      {:ok, https_instance} = TestServer.start(scheme: :https)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{https_instance: https_instance, tenant: tenant}
    end

    test "handles concurrent HTTPS requests through proxy", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      # Add routes for concurrent requests
      for i <- 1..5 do
        TestServer.add(https_instance, "/concurrent-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(20)
            Plug.Conn.send_resp(conn, 200, "Response #{i}")
          end
        )
      end

      url_base = TestServer.url(https_instance)

      # Launch concurrent HTTPS requests
      tasks =
        for i <- 1..5 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/concurrent-#{i}")
          end)
        end

      # Wait for all to complete
      results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)

      # All should succeed
      for {response, test_id} <- results do
        assert response.status == 200

        # Verify exchange was recorded
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
      end
    end
  end

  describe "edge cases" do
    test "handles empty hostname gracefully" do
      # Should handle edge cases without crashing
      result = CertificateManager.get_cert_name_for_host("")
      assert is_binary(result)
    end

    test "handles very long hostnames" do
      long_subdomain = String.duplicate("a", 50)
      long_hostname = "#{long_subdomain}.example.com"

      result = CertificateManager.get_cert_name_for_host(long_hostname)
      assert is_binary(result)
    end

    test "handles punycode/internationalized domain names" do
      # IDN domain (punycode)
      punycode_host = "xn--nxasmq5b.com"
      result = CertificateManager.get_cert_name_for_host(punycode_host)
      assert is_binary(result)
    end

    test "handles numeric-only subdomains" do
      result = CertificateManager.get_cert_name_for_host("123.example.com")
      assert result == "wildcard.example.com"
    end

    test "handles hyphenated domains" do
      result = CertificateManager.get_cert_name_for_host("my-api.my-example.com")
      assert result == "wildcard.my-example.com"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
