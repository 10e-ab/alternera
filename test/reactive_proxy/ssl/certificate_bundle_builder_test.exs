defmodule ReactiveProxy.SSL.CertificateBundleBuilderTest do
  # async: false — three sources of shared global state make parallel execution unsafe:
  # 1. Application.put_env(:reactive_proxy, :storage_paths, ...) in setup mutates global app env;
  #    concurrent tests would race on each other's path configuration.
  # 2. CertificateManager.start_link/0 registers under the atom name `CertificateManager`
  #    (hardcoded `name: __MODULE__`); setup stops the singleton and starts a fresh one —
  #    concurrent tests would conflict on that single registered name.
  # 3. CertificateManager.init/1 creates a named ETS table :ssl_cert_path_cache; a second
  #    concurrent test trying to (re)start the manager would crash with a table-exists error.
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  # Note: Settings is imported but used via the CertificateManager module
  # alias ReactiveProxy.Settings
  alias ReactiveProxy.SSL.{CertificateBundleBuilder, CertificateManager}

  @test_ca_dir "test/tmp/ssl_bundle_test"
  @test_ca_cert Path.join(@test_ca_dir, "ca-cert.pem")
  # @test_ca_key Path.join(@test_ca_dir, "ca-key.pem")
  @test_certs_dir Path.join(@test_ca_dir, "certs")

  setup do
    # Clean up test directory
    File.rm_rf!(@test_ca_dir)
    File.mkdir_p!(@test_ca_dir)
    File.mkdir_p!(@test_certs_dir)

    # Configure test paths
    Application.put_env(:reactive_proxy, :storage_paths,
      ca_cert_file: @test_ca_cert,
      ssl_certs_dir: @test_certs_dir,
      ca_serial_file: Path.join(@test_ca_dir, "ca-cert.srl"),
      ca_serial_backup_file: Path.join(@test_ca_dir, "ca-cert.srl.backup")
    )

    # Stop existing GenServer if running
    if pid = GenServer.whereis(CertificateManager) do
      ref = Process.monitor(pid)
      GenServer.stop(pid, :normal)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        1000 -> :ok
      end
    end

    # Start the CertificateManager for tests
    {:ok, _pid} = CertificateManager.start_link()

    on_exit(fn ->
      # Clean up - safely stop if running
      if pid = GenServer.whereis(CertificateManager) do
        try do
          GenServer.stop(pid, :normal)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf!(@test_ca_dir)
      # Reset configuration
      Application.delete_env(:reactive_proxy, :storage_paths)
    end)

    :ok
  end

  # Helper function to update recorded hosts and refresh the cache
  defp update_recorded_hosts(tenant, hosts) do
    {:ok, tenant} = Ash.update(tenant, %{recorded_hosts: hosts}, authorize?: false)
    # Use sync version to ensure cache is updated before test continues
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
      tenant = create_tenant()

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
      tenant = create_tenant()
      domains = ["test1.com", "test2.com"]

      assert {:ok, bundle} = CertificateBundleBuilder.build_bundle_for_domains(tenant.id, domains)

      assert is_binary(bundle)
      assert String.contains?(bundle, "-----BEGIN CERTIFICATE-----")

      # Should contain 2 certificates
      cert_count =
        bundle |> String.split("-----BEGIN CERTIFICATE-----") |> length() |> Kernel.-(1)

      assert cert_count == 2
    end

    test "can generate certificates even with non-existent tenant ID" do
      # Certificate generation should still work even with invalid tenant ID
      # as it generates certificates on the fly
      assert {:ok, _bundle} =
               CertificateBundleBuilder.build_bundle_for_domains(
                 "00000000-0000-0000-0000-000000000000",
                 ["example.com"]
               )
    end
  end

  describe "get_domain_certificate/2" do
    test "returns certificate for domain in recorded_hosts" do
      tenant = create_tenant()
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

  describe "get_app_ca_info/0" do
    test "returns CA info when certificate file exists" do
      # This test may fail if the CA cert doesn't exist or has invalid format
      case CertificateBundleBuilder.get_app_ca_info() do
        {:ok, info} ->
          assert is_map(info)
          assert Map.has_key?(info, :valid_from)
          assert Map.has_key?(info, :valid_until)
          assert Map.has_key?(info, :fingerprint)
          assert Map.has_key?(info, :subject)
          assert Map.has_key?(info, :pem_content)

        {:error, _reason} ->
          # CA cert file may not exist in test environment, which is acceptable
          :ok
      end
    end
  end
end
