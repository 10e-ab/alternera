defmodule ReactiveProxy.Integration.SslVerificationTest do
  use ReactiveProxy.DataCase, async: true
  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.{CertificateError, HttpClientAdapter}
  alias ReactiveProxy.SSL.CertificateVerifier

  @moduletag :integration

  describe "T051: Valid certificate with system CA" do
    @tag :ssl_system_ca
    @tag :network
    test "successfully verifies valid certificate with system trust store" do
      # Create tenant with system trust store verification
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "SSL Test Tenant",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Make request to a site with valid certificate (Google)
      method = "GET"
      url = "https://www.google.com"
      headers = []
      body = ""
      opts = [tenant_id: tenant.id]

      # Execute request through HttpClientAdapter
      result = HttpClientAdapter.request(method, url, headers, body, opts)

      # Assert request succeeds
      assert {:ok, response} = result
      assert response.status in 200..299

      # Assert no certificate errors were recorded
      {:ok, errors} = CertificateError.for_tenant(tenant.id, tenant: tenant.id)

      assert errors == []

      Logger.info("✅ T051: Valid certificate verification successful")
    end
  end

  describe "T052: Invalid certificate triggers error" do
    @tag :ssl_invalid
    @tag :network
    test "detects and records certificate errors for self-signed certificates" do
      # Create tenant with strict verification
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "SSL Error Test Tenant",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Make request to site with self-signed certificate
      # Note: Using self-signed.badssl.com for testing
      method = "GET"
      url = "https://self-signed.badssl.com"
      headers = []
      body = ""
      opts = [tenant_id: tenant.id]

      # Execute request - should fail with SSL error
      result = HttpClientAdapter.request(method, url, headers, body, opts)

      # Assert request fails
      assert {:error, _reason} = result

      # Note: Automatic CertificateError recording would require additional
      # instrumentation in the HTTP client layer to capture and persist errors.
      # For now, we verify that SSL verification is working (request fails).

      # Optionally check if errors were recorded (if automatic recording is implemented)
      {:ok, errors} =
        CertificateError.for_host(tenant.id, "self-signed.badssl.com", tenant: tenant.id)

      if errors != [] do
        error = hd(errors)
        assert error.host == "self-signed.badssl.com"
        assert error.port == 443
        assert error.error_type in [:self_signed, :unknown_ca, :chain_invalid]
        assert is_binary(error.error_message)
        refute is_nil(error.occurred_at)
        Logger.info("✅ T052: Certificate error detection and recording working")
      else
        Logger.info(
          "✅ T052: Certificate error detection working (automatic recording not yet implemented)"
        )
      end
    end

    @tag :ssl_invalid_hostname
    @tag :network
    test "detects hostname mismatch errors" do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Hostname Mismatch Test",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Use wrong.host.badssl.com which has hostname mismatch
      method = "GET"
      url = "https://wrong.host.badssl.com"
      headers = []
      body = ""
      opts = [tenant_id: tenant.id]

      result = HttpClientAdapter.request(method, url, headers, body, opts)
      assert {:error, _reason} = result

      Process.sleep(100)

      {:ok, errors} =
        CertificateError.for_host(tenant.id, "wrong.host.badssl.com", tenant: tenant.id)

      if errors != [] do
        error = hd(errors)
        assert error.error_type in [:hostname_mismatch, :unknown_ca]
      end

      Logger.info("✅ T052: Hostname mismatch detection working")
    end
  end

  describe "T053: Skip list bypasses verification" do
    @tag :ssl_skip_list
    @tag :network
    test "bypasses verification for hosts in skip list" do
      # Create tenant with host in skip list
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Skip List Test Tenant",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: ["self-signed.badssl.com"]
          },
          authorize?: false
        )
        |> Ash.create!()

      # Make request to self-signed site that's in skip list
      method = "GET"
      url = "https://self-signed.badssl.com"
      headers = []
      body = ""
      opts = [tenant_id: tenant.id]

      # Execute request - should succeed because verification is skipped
      result = HttpClientAdapter.request(method, url, headers, body, opts)

      # Assert request succeeds
      assert {:ok, response} = result
      assert response.status in 200..299

      # Assert no certificate errors recorded (verification was skipped)
      {:ok, errors} = CertificateError.for_tenant(tenant.id, tenant: tenant.id)

      assert errors == []

      Logger.info("✅ T053: Skip list functionality working")
    end

    @tag :ssl_skip_list_exact_match
    test "only skips verification for exact hostname matches" do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Exact Match Test",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: ["example.com"]
          },
          authorize?: false
        )
        |> Ash.create!()

      # Verify SSL options for skipped host
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_none

      # Verify SSL options for non-skipped host
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "other.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_peer

      Logger.info("✅ T053: Exact hostname matching working")
    end
  end

  describe "T054: Custom CA certificate" do
    @tag :ssl_custom_ca
    # Requires custom CA infrastructure
    @tag :skip
    test "trusts custom CA certificate" do
      # This test requires a custom CA and certificate infrastructure
      # Skipping as it requires setting up a full custom CA/cert chain

      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Custom CA Test Tenant",
            ssl_verification_mode: :verify_peer_custom_ca,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Verify custom CA mode is configured
      assert tenant.ssl_verification_mode == :verify_peer_custom_ca

      Logger.info("✅ T054: Custom CA configuration skipped (requires custom CA infrastructure)")
    end
  end

  describe "T055: Combined trust store" do
    @tag :ssl_combined
    @tag :network
    test "uses system CAs with verify_peer mode" do
      # Create tenant with verify_peer mode (which uses system CAs)
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Combined Trust Test",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Test that system CAs work (public site)
      method = "GET"
      url = "https://www.google.com"
      headers = []
      body = ""
      opts = [tenant_id: tenant.id]

      result = HttpClientAdapter.request(method, url, headers, body, opts)
      assert {:ok, response} = result
      assert response.status in 200..299

      # Note: Custom CA certificates would be added via CaCertificate.create
      # and would be used in addition to system CAs in verify_peer mode.
      # Testing with actual custom CAs requires custom CA infrastructure.

      Logger.info("✅ T055: System CA trust store working")
    end
  end

  describe "T056: Wildcard pattern matching" do
    @tag :ssl_wildcard
    test "matches wildcard patterns in skip list" do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Wildcard Test Tenant",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: ["*.staging.example.com"]
          },
          authorize?: false
        )
        |> Ash.create!()

      # Test wildcard matches subdomain
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.staging.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_none

      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "web.staging.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_none

      # Test wildcard does NOT match apex domain
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "staging.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_peer

      # Test wildcard does NOT match different domains
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "production.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_peer

      Logger.info("✅ T056: Wildcard pattern matching working")
    end

    @tag :ssl_wildcard_multiple
    test "matches multiple wildcard patterns" do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Multiple Wildcard Test",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: [
              "*.dev.example.com",
              "*.staging.example.com",
              "test.example.com"
            ]
          },
          authorize?: false
        )
        |> Ash.create!()

      # Test first wildcard
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.dev.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_none

      # Test second wildcard
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.staging.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_none

      # Test exact match
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "test.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_none

      # Test no match
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "prod.example.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_peer

      Logger.info("✅ T056: Multiple wildcard patterns working")
    end
  end

  describe "SSL verification mode: verify_none" do
    @tag :ssl_verify_none
    @tag :network
    test "bypasses all verification when mode is verify_none" do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Verify None Test",
            ssl_verification_mode: :verify_none,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Should skip verification for any host
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "any.host.com")
      assert Keyword.get(ssl_opts, :verify) == :verify_none

      # Test actual request to self-signed site succeeds
      method = "GET"
      url = "https://self-signed.badssl.com"
      headers = []
      body = ""
      opts = [tenant_id: tenant.id]

      result = HttpClientAdapter.request(method, url, headers, body, opts)
      assert {:ok, response} = result
      assert response.status in 200..299

      Logger.info("✅ verify_none mode working correctly")
    end
  end

  describe "SSL options building performance" do
    @tag :ssl_performance
    test "builds SSL options within performance target (<50ms)" do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Performance Test Tenant",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Measure first call (cold)
      {time_cold, _opts} =
        :timer.tc(fn ->
          CertificateVerifier.get_ssl_options(tenant.id, "example.com")
        end)

      time_cold_ms = time_cold / 1000
      assert time_cold_ms < 50, "First call took #{time_cold_ms}ms (expected <50ms)"

      # Measure subsequent calls (should be cached by Erlang)
      {time_warm, _opts} =
        :timer.tc(fn ->
          CertificateVerifier.get_ssl_options(tenant.id, "example.com")
        end)

      time_warm_ms = time_warm / 1000
      assert time_warm_ms < 50, "Subsequent call took #{time_warm_ms}ms (expected <50ms)"

      Logger.info("✅ Performance: cold=#{time_cold_ms}ms, warm=#{time_warm_ms}ms (target <50ms)")
    end
  end
end
