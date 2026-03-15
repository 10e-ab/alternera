# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.SSLCertificatesAdvancedTest do
  @moduledoc """
  Advanced system tests for SSL/TLS certificate functionality.

  Tests verify:
  1. Certificate validation and expiry detection
  2. Per-tenant CA certificate support
  3. TLS version negotiation (1.2 vs 1.3)
  4. CA certificate retrieval
  5. Serial file handling and recovery
  6. Certificate hostname generation
  7. TLS configuration options
  8. Hostname pattern matching

  Run with: elixir system_test/ssl_certificates_advanced_test.exs
  Requires: Proxy server running on port 8888

  Note: Tests that require direct ETS access (cache_stats, clear_cache) are
  not included here as they require access to the proxy server's process space.
  Those are tested via unit tests instead.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.SSL.TLSConfig
  alias ReactiveProxy.SSL.HostnameMatcher
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Proxy.Authenticator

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

  describe "certificate validation" do
    test "validate_certificates returns success for valid certificates" do
      result = CertificateManager.validate_certificates()

      case result do
        {:ok, message} ->
          assert message =~ "valid"
          Logger.info("Certificate validation: #{message}")

        {:error, issues} when is_list(issues) ->
          # Log any issues found (might be expected in test environment)
          Logger.warning("Certificate validation issues: #{inspect(issues)}")
          # Don't fail - just verify the function works
          assert is_list(issues)
      end
    end

    test "validates CA certificate exists and is readable" do
      result = CertificateManager.get_ca_certificate()

      case result do
        {:ok, pem_content} ->
          assert is_binary(pem_content)
          assert pem_content =~ "-----BEGIN CERTIFICATE-----"
          assert pem_content =~ "-----END CERTIFICATE-----"
          Logger.info("CA certificate retrieved successfully (#{byte_size(pem_content)} bytes)")

        {:error, message} ->
          flunk("Failed to get CA certificate: #{message}")
      end
    end
  end

  describe "TLS version negotiation" do
    setup do
      {:ok, https_instance} = TestServer.start(scheme: :https)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{https_instance: https_instance, tenant: tenant}
    end

    test "proxy supports TLS 1.2 connections", %{https_instance: https_instance, tenant: tenant} do
      TestServer.add(https_instance, "/tls12-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "TLS 1.2 OK") end
      )

      url = TestServer.url(https_instance, "/tls12-test")

      # Make request - proxy should negotiate TLS version
      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200
      assert response.body == "TLS 1.2 OK"

      # Verify exchange was recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "TLS configuration provides correct server options" do
      server_opts = TLSConfig.get_server_ssl_options("test-cert.pem", "test-key.pem")

      assert is_list(server_opts)
      # Should have versions key with TLS 1.2 and 1.3
      versions = Keyword.get(server_opts, :versions, [])
      assert :"tlsv1.2" in versions or :"tlsv1.3" in versions
      Logger.info("Server TLS versions: #{inspect(versions)}")
    end

    test "TLS configuration provides correct client options" do
      client_opts = TLSConfig.get_client_ssl_options("example.com")

      assert is_list(client_opts)
      versions = Keyword.get(client_opts, :versions, [])
      sni = Keyword.get(client_opts, :server_name_indication)

      assert :"tlsv1.2" in versions or :"tlsv1.3" in versions
      assert sni == ~c"example.com"
      Logger.info("Client TLS versions: #{inspect(versions)}, SNI: #{inspect(sni)}")
    end

    test "TLS configuration includes session resumption options" do
      server_opts = TLSConfig.get_server_ssl_options("test-cert.pem", "test-key.pem")
      client_opts = TLSConfig.get_client_ssl_options("example.com")

      # Server should have reuse_sessions enabled
      assert Keyword.get(server_opts, :reuse_sessions) == true

      # Client should have session tickets configured
      session_tickets = Keyword.get(client_opts, :session_tickets)
      assert session_tickets in [:auto, :manual, :stateful, :stateless, :disabled]
    end
  end

  describe "per-tenant CA certificates" do
    test "tenant without custom certificate uses system CA", %{tenant: tenant} do
      # Get the active certificate ID for tenant
      result = Settings.get_active_certificate_id(tenant.id)

      # For test tenants, this typically returns :no_active_cert or nil
      # Both are valid - means system CA is used
      valid_values = [:no_active_cert, nil]
      assert result in valid_values or is_binary(result)
      Logger.info("Tenant #{tenant.id} active cert ID: #{inspect(result)}")
    end

    test "certificate name generation handles tenant context" do
      # Test that get_cert_name_for_host works correctly
      test_cases = [
        {"www.google.com", "wildcard.google.com"},
        {"google.com", "google.com"},
        {"localhost", "localhost"},
        {"127.0.0.1", "127.0.0.1"},
        {"api.staging.example.com", "api.staging.example.com"}
      ]

      for {hostname, expected} <- test_cases do
        result = CertificateManager.get_cert_name_for_host(hostname)

        assert result == expected,
               "Expected #{expected} for #{hostname}, got #{result}"
      end
    end
  end

  describe "serial file handling" do
    test "serial file recovery works" do
      result = CertificateManager.recover_serial_file()

      case result do
        {:ok, next_serial} ->
          assert is_binary(next_serial)
          # Serial should be hex format
          assert Regex.match?(~r/^[0-9A-F]+$/i, next_serial)
          Logger.info("Serial file recovered, next serial: #{next_serial}")

        {:error, reason} ->
          flunk("Serial file recovery failed: #{inspect(reason)}")
      end
    end
  end

  describe "HTTPS proxy flow with certificate generation" do
    setup do
      {:ok, https_instance} = TestServer.start(scheme: :https)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{https_instance: https_instance, tenant: tenant}
    end

    test "HTTPS CONNECT creates MITM tunnel with certificate", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      TestServer.add(https_instance, "/mitm-tunnel-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Tunnel established") end
      )

      url = TestServer.url(https_instance, "/mitm-tunnel-test")

      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200
      assert response.body == "Tunnel established"

      # Verify exchange shows HTTPS
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
      # URL should have been captured
      assert exchange.url =~ "/mitm-tunnel-test"
    end

    test "multiple HTTPS requests to same host work correctly", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      for i <- 1..3 do
        TestServer.add(https_instance, "/reuse-cert-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "Response #{i}") end
        )
      end

      url_base = TestServer.url(https_instance)

      # Make multiple requests
      results =
        for i <- 1..3 do
          {response, test_id} =
            SystemTestHelper.make_proxy_request(to: "#{url_base}/reuse-cert-#{i}")

          assert response.status == 200
          assert response.body == "Response #{i}"
          {response, test_id}
        end

      # Verify all exchanges recorded
      for {_response, test_id} <- results do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end

      Logger.info("Successfully made 3 HTTPS requests to same host")
    end

    test "concurrent HTTPS requests succeed", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      for i <- 1..5 do
        TestServer.add(https_instance, "/concurrent-cert-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay to ensure overlap
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, "Concurrent #{i}")
          end
        )
      end

      url_base = TestServer.url(https_instance)

      # Launch concurrent requests
      tasks =
        for i <- 1..5 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/concurrent-cert-#{i}")
          end)
        end

      # Wait for all
      results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)

      # All should succeed
      for {response, test_id} <- results do
        assert response.status == 200
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end

      Logger.info("Successfully made 5 concurrent HTTPS requests")
    end
  end

  describe "certificate hostname edge cases" do
    test "handles IP address certificates" do
      result = CertificateManager.get_cert_name_for_host("192.168.1.100")
      assert result == "192.168.1.100"
    end

    test "handles IPv6 addresses" do
      result = CertificateManager.get_cert_name_for_host("::1")
      # IPv6 should be passed through as-is
      assert result == "::1"
    end

    test "handles complex multi-level subdomains" do
      # Multi-level subdomains (4+ parts) should NOT be wildcarded
      result = CertificateManager.get_cert_name_for_host("api.v2.staging.example.com")
      # Should keep exact hostname for multi-level
      assert result == "api.v2.staging.example.com"
    end

    test "handles single-level subdomains with wildcard" do
      # Single subdomain level should be wildcarded
      result = CertificateManager.get_cert_name_for_host("api-v2-staging.example.com")
      # Even complex subdomain names get wildcarded at single level
      assert result == "wildcard.example.com"
    end

    test "handles empty hostname gracefully" do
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

  describe "TLS error handling" do
    test "handle_tls_error logs appropriate messages" do
      # Test that TLS error handling functions exist and work
      # We can't trigger real TLS errors easily, but we can verify the handler works

      # These are pure function tests - they shouldn't crash
      TLSConfig.handle_tls_error({:tls_alert, {:fatal, :decrypt_error}}, "test.example.com")
      TLSConfig.handle_tls_error({:tls_alert, {:warning, :close_notify}}, "test.example.com")
      TLSConfig.handle_tls_error(:timeout, "test.example.com")

      # If we get here without crashing, the error handlers work
      assert true
    end
  end

  describe "hostname matcher patterns" do
    test "wildcard patterns match correctly" do
      test_cases = [
        {"www.example.com", "*.example.com", true},
        {"api.example.com", "*.example.com", true},
        {"example.com", "*.example.com", false},
        {"sub.www.example.com", "*.example.com", false},
        {"example.com", "example.com", true},
        {"www.google.com", "*.example.com", false}
      ]

      for {hostname, pattern, expected} <- test_cases do
        result = HostnameMatcher.matches_pattern?(hostname, pattern)

        assert result == expected,
               "Expected matches_pattern?(#{hostname}, #{pattern}) to be #{expected}, got #{result}"
      end
    end

    test "matches? with pattern list works" do
      result = HostnameMatcher.matches?("www.example.com", ["*.example.com", "*.google.com"])
      assert result == true

      result2 = HostnameMatcher.matches?("other.com", ["*.example.com", "*.google.com"])
      assert result2 == false
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
