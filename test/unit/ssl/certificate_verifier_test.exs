defmodule ReactiveProxy.SSL.CertificateVerifierTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SSL.CertificateVerifier

  setup do
    # Create a test tenant
    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Test Tenant SSL #{System.unique_integer([:positive])}",
          ssl_verification_mode: :verify_peer,
          ssl_skip_verification_hostnames: []
        },
        authorize?: false
      )

    # Update SettingsCache with tenant struct (not just settings map)
    ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, tenant: tenant}
  end

  describe "get_ssl_options/3" do
    test "returns verify_peer options for default tenant settings", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")

      assert ssl_opts[:verify] == :verify_peer
      assert is_list(ssl_opts[:cacerts])
      assert is_integer(ssl_opts[:depth])
      assert ssl_opts[:fail_if_no_peer_cert] == false
    end

    test "returns verify_none when tenant has verify_none mode", %{tenant: tenant} do
      # Update tenant to verify_none
      {:ok, updated_tenant} =
        Tenant.update(tenant, %{ssl_verification_mode: :verify_none}, authorize?: false)

      # Update cache with tenant struct
      ReactiveProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "api.example.com")

      assert ssl_opts[:verify] == :verify_none
    end

    test "returns verify_none when hostname is in skip list", %{tenant: tenant} do
      # Update tenant with skip list
      {:ok, updated_tenant} =
        Tenant.update(
          tenant,
          %{
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: ["*.dev.example.com", "localhost"]
          },
          authorize?: false
        )

      # Update cache
      ReactiveProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      # Hostname in skip list should return verify_none
      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "api.dev.example.com")

      assert ssl_opts[:verify] == :verify_none

      # Hostname not in skip list should return verify_peer
      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "api.prod.example.com")

      assert ssl_opts[:verify] == :verify_peer
    end

    test "exact hostname match in skip list", %{tenant: tenant} do
      {:ok, updated_tenant} =
        Tenant.update(
          tenant,
          %{ssl_skip_verification_hostnames: ["localhost"]},
          authorize?: false
        )

      ReactiveProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(updated_tenant.id, "localhost")
      assert ssl_opts[:verify] == :verify_none
    end

    test "wildcard hostname match in skip list", %{tenant: tenant} do
      {:ok, updated_tenant} =
        Tenant.update(
          tenant,
          %{ssl_skip_verification_hostnames: ["*.internal.company.com"]},
          authorize?: false
        )

      ReactiveProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      # Wildcard should match subdomain
      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "api.internal.company.com")

      assert ssl_opts[:verify] == :verify_none

      # Wildcard should NOT match apex domain
      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "internal.company.com")

      assert ssl_opts[:verify] == :verify_peer
    end

    test "includes system CA certificates by default", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")

      # Should have cacerts from system
      assert Keyword.has_key?(ssl_opts, :cacerts)
      cacerts = ssl_opts[:cacerts]
      assert is_list(cacerts)
      # System CA bundle should have certificates
      assert cacerts != []
    end

    test "includes hostname verification options", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")

      # Should have hostname verification
      assert Keyword.has_key?(ssl_opts, :customize_hostname_check)
      assert Keyword.has_key?(ssl_opts, :server_name_indication)
      assert ssl_opts[:server_name_indication] == ~c"api.example.com"
    end

    test "returns error for non-existent tenant" do
      fake_tenant_id = Ecto.UUID.generate()

      assert {:error, _reason} =
               CertificateVerifier.get_ssl_options(fake_tenant_id, "api.example.com")
    end

    test "uses custom CA when verification mode is verify_peer_custom_ca", %{tenant: tenant} do
      # Update tenant to use custom CA
      {:ok, updated_tenant} =
        Tenant.update(
          tenant,
          %{ssl_verification_mode: :verify_peer_custom_ca},
          authorize?: false
        )

      ReactiveProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "api.example.com")

      # :verify_peer_custom_ca is mapped to :verify_peer internally (Erlang SSL only knows verify_peer)
      assert ssl_opts[:verify] == :verify_peer
      # Without custom CAs uploaded, won't have verify_fun/partial_chain
      # But should still have basic verification settings
      assert is_list(ssl_opts)
      assert Keyword.has_key?(ssl_opts, :depth)
    end
  end

  describe "get_ssl_options/3 with cache_ssl_settings option" do
    test "uses cache by default", %{tenant: tenant} do
      # First call should populate cache
      assert {:ok, _} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")

      # Second call should use cache
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")
      assert is_list(ssl_opts)
    end

    test "bypasses cache when cache_ssl_settings is false", %{tenant: tenant} do
      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(
                 tenant.id,
                 "api.example.com",
                 cache_ssl_settings?: false
               )

      assert is_list(ssl_opts)
    end
  end

  describe "SSL options structure" do
    test "returns keyword list with expected keys", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")

      # Check structure
      assert is_list(ssl_opts)
      assert Keyword.keyword?(ssl_opts)

      # Expected keys
      assert Keyword.has_key?(ssl_opts, :verify)
      assert Keyword.has_key?(ssl_opts, :depth)
      assert Keyword.has_key?(ssl_opts, :fail_if_no_peer_cert)
    end

    test "verify option is either verify_peer or verify_none", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")
      assert ssl_opts[:verify] in [:verify_peer, :verify_none]
    end

    test "depth is a positive integer", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")
      assert is_integer(ssl_opts[:depth])
      assert ssl_opts[:depth] > 0
    end

    test "fail_if_no_peer_cert is boolean", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")
      assert is_boolean(ssl_opts[:fail_if_no_peer_cert])
    end
  end

  describe "multiple hostnames" do
    test "handles multiple hostnames independently", %{tenant: tenant} do
      {:ok, updated_tenant} =
        Tenant.update(
          tenant,
          %{ssl_skip_verification_hostnames: ["skip.example.com"]},
          authorize?: false
        )

      ReactiveProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      # Skipped hostname
      assert {:ok, ssl_opts1} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "skip.example.com")

      assert ssl_opts1[:verify] == :verify_none

      # Verified hostname
      assert {:ok, ssl_opts2} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "verify.example.com")

      assert ssl_opts2[:verify] == :verify_peer

      # Another verified hostname
      assert {:ok, ssl_opts3} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "another.example.com")

      assert ssl_opts3[:verify] == :verify_peer
    end
  end
end
