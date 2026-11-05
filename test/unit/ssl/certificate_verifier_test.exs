defmodule AlterneraProxy.SSL.CertificateVerifierTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.SSL.CertificateVerifier
  alias AlterneraProxy.SSL.UpstreamCaCertificate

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
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, tenant: tenant}
  end

  describe "get_ssl_options/3" do
    test "returns verify_peer options for default tenant settings", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")

      assert ssl_opts[:verify] == :verify_peer
      assert is_list(ssl_opts[:cacerts])
      assert is_integer(ssl_opts[:depth])

      # Client-role opts list: `fail_if_no_peer_cert` is a SERVER-role
      # option and must no longer be emitted (028 research R12).
      refute Keyword.has_key?(ssl_opts, :fail_if_no_peer_cert)
    end

    test "returns verify_none when tenant has verify_none mode", %{tenant: tenant} do
      # Update tenant to verify_none
      {:ok, updated_tenant} =
        Tenant.update(tenant, %{ssl_verification_mode: :verify_none}, authorize?: false)

      # Update cache with tenant struct
      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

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
      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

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

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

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

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      # Wildcard should match subdomain
      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "api.internal.company.com")

      assert ssl_opts[:verify] == :verify_none

      # Wildcard should NOT match apex domain
      assert {:ok, ssl_opts} =
               CertificateVerifier.get_ssl_options(updated_tenant.id, "internal.company.com")

      assert ssl_opts[:verify] == :verify_peer
    end

    test "includes the installation's trusted roots by default", %{tenant: tenant} do
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")

      # The trusted roots: the host's store, less what is turned off
      assert Keyword.has_key?(ssl_opts, :cacerts)
      cacerts = ssl_opts[:cacerts]
      assert is_list(cacerts)
      # The list is never empty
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

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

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

  describe "the custom CA cache" do
    test "caches a tenant's custom CA certificates and drops them on a write", %{tenant: tenant} do
      {:ok, updated} =
        Tenant.update(tenant, %{ssl_verification_mode: :verify_peer_custom_ca}, authorize?: false)

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated.id, updated)
      CertificateVerifier.init_cache()
      on_exit(fn -> CertificateVerifier.invalidate_ca_cache(updated.id) end)

      # The first dial reads and caches, here a tenant with no certificates.
      assert {:ok, _opts} = CertificateVerifier.get_ssl_options(updated.id, "api.example.com")

      assert [{_tenant, [], expiry}] = :ets.lookup(:upstream_ca_certificate_cache, updated.id)
      assert expiry > System.monotonic_time(:millisecond)

      # A write drops the entry once its transaction is through, so the
      # next dial reads the new set.
      assert {:ok, _cert} =
               UpstreamCaCertificate.create(ca_attrs(updated),
                 authorize?: false,
                 tenant: updated.id
               )

      assert :ets.lookup(:upstream_ca_certificate_cache, updated.id) == []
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

    test "fail_if_no_peer_cert (server-role option) is never emitted", %{tenant: tenant} do
      # Removed in 028 (research R12): it's a server-role option that spent
      # years in this client-role opts list, inert but misleading.
      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "api.example.com")
      refute Keyword.has_key?(ssl_opts, :fail_if_no_peer_cert)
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

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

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

  describe "client identity emission (028, contracts/identity_selection.md §2)" do
    alias AlterneraProxy.SSL.ClientIdentityStore
    alias AlterneraProxy.SSL.UpstreamClientCertificate
    alias AlterneraProxy.Test.MtlsFixtures

    defp create_client_cert!(tenant, overrides) do
      fx = MtlsFixtures.fixtures()

      params =
        Map.merge(
          %{
            name: "verifier-test-#{System.unique_integer([:positive])}",
            cert_pem: fx.client.cert_pem,
            chain_pem: fx.client.chain_pem,
            key_pem: fx.client.key_pem_plain,
            host_patterns: ["mtls.example.com"]
          },
          overrides
        )

      UpstreamClientCertificate
      |> Ash.Changeset.for_create(:create, params, tenant: tenant.id, authorize?: false)
      |> Ash.create!()
    end

    test "matching host: certs_keys emitted leaf-first, base opts untouched", %{tenant: tenant} do
      fx = MtlsFixtures.fixtures()

      # Baseline BEFORE any identity exists.
      assert {:ok, baseline} = CertificateVerifier.get_ssl_options(tenant.id, "mtls.example.com")
      refute Keyword.has_key?(baseline, :certs_keys)

      create_client_cert!(tenant, %{})

      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "mtls.example.com")

      assert [%{cert: cert_ders, key: {key_type, key_der}}] = ssl_opts[:certs_keys]
      assert cert_ders == [fx.client.cert_der | fx.client.chain_ders]
      assert is_atom(key_type) and is_binary(key_der)

      # Identity is ADDITIVE: everything else byte-identical to baseline.
      assert Keyword.delete(ssl_opts, :certs_keys) == baseline
    end

    test "non-matching host: opts identical to pre-feature baseline (FR-006)", %{tenant: tenant} do
      assert {:ok, baseline} = CertificateVerifier.get_ssl_options(tenant.id, "plain.example.com")

      create_client_cert!(tenant, %{host_patterns: ["only.mtls.example.com"]})

      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "plain.example.com")
      assert ssl_opts == baseline
      refute Keyword.has_key?(ssl_opts, :certs_keys)
    end

    test "skip-list host + identity: BOTH verify_none and certs_keys (debug combination)", %{
      tenant: tenant
    } do
      {:ok, updated_tenant} =
        Tenant.update(
          tenant,
          %{ssl_skip_verification_hostnames: ["mtls.example.com"]},
          authorize?: false
        )

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      create_client_cert!(tenant, %{})

      assert {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant.id, "mtls.example.com")

      # Identity is orthogonal to OUR verification of THEM — presenting the
      # cert must survive verify_none, or the first debugging session on a
      # new mTLS endpoint silently loses the identity.
      assert ssl_opts[:verify] == :verify_none
      assert [%{cert: _, key: _}] = ssl_opts[:certs_keys]
    end

    test "poisoned identity fails closed, never silently identity-less (FR-011)", %{
      tenant: tenant
    } do
      cert = create_client_cert!(tenant, %{})

      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(c in "upstream_client_certificates",
            where: c.id == type(^cert.id, :binary_id),
            update: [set: [key_pem_encrypted: "corrupt-not-a-vault-blob"]]
          ),
          []
        )

      :ok = ClientIdentityStore.refresh_tenant(tenant.id)

      assert {:error, {:client_identity_unavailable, _fp}} =
               CertificateVerifier.get_ssl_options(tenant.id, "mtls.example.com")
    end

    test "get_ssl_options_with_identity/3 returns the selected fingerprint for pool keys", %{
      tenant: tenant
    } do
      fx = MtlsFixtures.fixtures()

      assert {:ok, _opts, nil} =
               CertificateVerifier.get_ssl_options_with_identity(tenant.id, "plain.example.com")

      create_client_cert!(tenant, %{})

      assert {:ok, opts, fingerprint} =
               CertificateVerifier.get_ssl_options_with_identity(tenant.id, "mtls.example.com")

      assert fingerprint == fx.client.fingerprint_sha256
      assert Keyword.has_key?(opts, :certs_keys)

      # /2 stays a plain delegate — same opts, no tuple change for
      # WS/replay call sites.
      assert {:ok, plain_opts} =
               CertificateVerifier.get_ssl_options(tenant.id, "mtls.example.com")

      assert plain_opts == opts
    end
  end

  # The shape the SSL Verification tab sends after parsing an upload.
  defp ca_attrs(tenant) do
    unique = System.unique_integer([:positive])
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    %{
      tenant_id: tenant.id,
      name: "Corp Root #{unique}",
      description: "cache test",
      cert_pem: "-----BEGIN CERTIFICATE-----\nMIIBtest\n-----END CERTIFICATE-----\n",
      subject: "CN=Corp Root #{unique}",
      issuer: "CN=Corp Root #{unique}",
      valid_from: now,
      valid_until: DateTime.add(now, 365, :day),
      fingerprint_sha256: Base.encode16(:crypto.hash(:sha256, "cert-#{unique}"), case: :lower),
      serial_number: Integer.to_string(unique),
      key_type: "RSA",
      key_size: 2048
    }
  end
end
