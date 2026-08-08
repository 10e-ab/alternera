defmodule ReactiveProxy.SSL.CertificateBundleBuilderTest do
  # Each test gets its own CertificateManager instance (unique GenServer name +
  # ETS table) rooted at its own temp directory, via
  # `CertificateManager.start_test_instance/1` — nothing here touches the global
  # singleton or the `:storage_paths` application env.
  use ReactiveProxy.DataCase, async: true
  # The active-CA lookup is a DB read performed inside SettingsCache itself, so
  # this module's isolated cache needs a sandbox connection.
  @moduletag :settings_cache_db
  import ReactiveProxy.TestHelpers

  # Note: Settings is imported but used via the CertificateManager module
  # alias ReactiveProxy.Settings
  alias ReactiveProxy.SSL.{CertificateBundleBuilder, CertificateManager, TenantCaProvisioner}

  @test_ca_root "test/tmp/ssl_bundle_test"

  setup do
    # Per-test directory: concurrent tests must not share a CA file, a leaf dir,
    # or a serial file.
    ca_dir = Path.join(@test_ca_root, "bundle-#{System.unique_integer([:positive])}")
    certs_dir = Path.join(ca_dir, "certs")
    File.mkdir_p!(certs_dir)

    storage_paths = [
      ca_cert_file: Path.join(ca_dir, "ca-cert.pem"),
      ssl_certs_dir: certs_dir,
      ca_serial_file: Path.join(ca_dir, "ca-cert.srl"),
      ca_serial_backup_file: Path.join(ca_dir, "ca-cert.srl.backup")
    ]

    # Linked to the test process, so it dies with it — no explicit stop.
    {:ok, _pid} = CertificateManager.start_test_instance(storage_paths)

    on_exit(fn -> File.rm_rf!(ca_dir) end)

    %{ca_dir: ca_dir, storage_paths: storage_paths}
  end

  # Helper function to update recorded hosts and refresh the cache
  defp update_recorded_hosts(tenant, hosts) do
    {:ok, tenant} = Ash.update(tenant, %{recorded_hosts: hosts}, authorize?: false)
    # Use sync version to ensure cache is updated before test continues
    ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  # Give the tenant its own active CA. Since the CA-removal invariant, leaf
  # signing (and therefore bundle building) requires an active tenant CA —
  # the tenant-create hook that would provision one is sandbox-skipped, so
  # tests must provision explicitly. Provisioning also refreshes the settings
  # cache and materializes the CA files under the configured test dir.
  defp provision_active_ca(tenant) do
    assert {:ok, _cert} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
    # Provisioning refreshes the cache via an async cast; force a synchronous
    # cache update so the active-cert id is visible before the test proceeds
    # (the recorded-hosts path re-syncs via update_recorded_hosts, but the
    # bare-domains path would otherwise race the async refresh).
    ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  describe "build_bundle_for_recorded_hosts/1" do
    test "returns error when tenant has no recorded hosts" do
      tenant = create_tenant()

      assert {:error, :no_recorded_hosts} =
               CertificateBundleBuilder.build_bundle_for_recorded_hosts(tenant.id)
    end

    test "builds bundle for tenant with recorded hosts" do
      tenant = create_tenant() |> provision_active_ca()

      # Add recorded hosts
      tenant = update_recorded_hosts(tenant, ["example.com", "api.example.com"])

      # This will generate certificates on demand
      assert {:ok, bundle} = CertificateBundleBuilder.build_bundle_for_recorded_hosts(tenant.id)

      # Verify bundle contains PEM certificate data
      assert is_binary(bundle)
      assert String.contains?(bundle, "-----BEGIN CERTIFICATE-----")
      assert String.contains?(bundle, "-----END CERTIFICATE-----")

      # Should contain 2 certificates (one for each domain)
      cert_count =
        bundle |> String.split("-----BEGIN CERTIFICATE-----") |> length() |> Kernel.-(1)

      assert cert_count == 2
    end
  end

  describe "build_bundle_for_domains/2" do
    test "builds bundle for specific domains" do
      tenant = create_tenant() |> provision_active_ca()
      domains = ["test1.com", "test2.com"]

      assert {:ok, bundle} = CertificateBundleBuilder.build_bundle_for_domains(tenant.id, domains)

      assert is_binary(bundle)
      assert String.contains?(bundle, "-----BEGIN CERTIFICATE-----")

      # Should contain 2 certificates
      cert_count =
        bundle |> String.split("-----BEGIN CERTIFICATE-----") |> length() |> Kernel.-(1)

      assert cert_count == 2
    end

    test "returns :no_active_ca for a tenant with no active CA" do
      # CA-removal invariant: a tenant (here a non-existent one) with no active
      # CA cannot have leaves signed — no more system-CA fallback — so bundle
      # building refuses rather than MITM-ing with an untrusted cert.
      assert {:error, :no_active_ca} =
               CertificateBundleBuilder.build_bundle_for_domains(
                 "00000000-0000-0000-0000-000000000000",
                 ["example.com"]
               )
    end
  end

  describe "get_domain_certificate/2" do
    test "returns certificate for domain in recorded_hosts" do
      tenant = create_tenant() |> provision_active_ca()
      domain = "secure.example.com"

      # Add to recorded hosts
      _tenant = update_recorded_hosts(tenant, [domain])

      assert {:ok, cert_pem} = CertificateBundleBuilder.get_domain_certificate(tenant.id, domain)

      assert is_binary(cert_pem)
      assert String.contains?(cert_pem, "-----BEGIN CERTIFICATE-----")
      assert String.contains?(cert_pem, "-----END CERTIFICATE-----")
    end

    test "returns error for domain not in recorded_hosts" do
      tenant = create_tenant()

      _tenant = update_recorded_hosts(tenant, ["allowed.com"])

      assert {:error, :not_recorded} =
               CertificateBundleBuilder.get_domain_certificate(tenant.id, "notallowed.com")
    end

    test "returns error when tenant has no recorded hosts" do
      tenant = create_tenant()

      assert {:error, :not_recorded} =
               CertificateBundleBuilder.get_domain_certificate(tenant.id, "any.com")
    end
  end
end
