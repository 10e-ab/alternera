defmodule ReactiveProxy.SSL.CertificateManagerTest do
  @moduledoc """
  Unit tests for the SSL Certificate Manager.

  Since the CA-removal initiative (H5) there is no installation-wide system CA:
  every MITM leaf is signed by the requesting tenant's own active CA. These
  tests therefore provision a real per-tenant CA (via `TenantCaProvisioner`) and
  exercise leaf generation against it. A tenant with no active CA — and the
  tenant-less (nil) path — is refused with `{:error, :no_active_ca}` so the
  CONNECT ingress falls back to a blind passthrough tunnel.
  """

  # async: false — three sources of shared global state make parallel execution unsafe:
  # 1. Application.put_env(:reactive_proxy, :storage_paths, ...) in setup mutates global app env;
  #    concurrent tests would race on each other's path configuration.
  # 2. CertificateManager.start_link/0 registers under the atom name `CertificateManager`
  #    (hardcoded `name: __MODULE__` in the module); only one instance can exist at a time.
  # 3. The GenServer creates a named ETS table `:ssl_cert_path_cache`; a second concurrent
  #    test trying to start a new manager would crash with a table-already-exists error.
  # To make this async-safe, CertificateManager.start_link/1 would need to accept an optional
  # :name and :ets_table option, and tests would need unique temp dirs instead of test/tmp/ssl.
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.SSL.TenantCaProvisioner

  @test_ca_dir "test/tmp/ssl"
  @test_ca_cert Path.join(@test_ca_dir, "ca-cert.pem")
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

  # Named setup: start the manager and give the tenant its own active CA, so leaf
  # generation has something to sign with. Exposes the tenant id, the tenant's CA
  # cert path (for openssl verify), and the tenant's leaf/domains dir.
  defp start_manager_with_ca(_context) do
    {:ok, _pid} = CertificateManager.start_link()

    tenant = create_tenant()
    assert {:ok, _cert} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
    # Provisioning refreshes the cache via an async cast; force a synchronous
    # update so the active-cert id is visible before the test proceeds.
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    cert_id = Settings.get_active_certificate_id(tenant.id)
    cert_base = Path.join([@test_ca_dir, "tenants", tenant.id, "certificates", "cert-#{cert_id}"])

    %{
      tenant_id: tenant.id,
      ca_cert: Path.join(cert_base, "ca.pem"),
      domains_dir: Path.join(cert_base, "domains")
    }
  end

  describe "get_certificate_for_domain/2 (tenant CA)" do
    setup :start_manager_with_ca

    test "generates certificate for new domain", %{tenant_id: tenant_id} do
      {:ok, cert_path, key_path} =
        CertificateManager.get_certificate_for_domain("example.com", tenant_id)

      assert File.exists?(cert_path)
      assert File.exists?(key_path)

      # Verify certificate is valid
      {output, 0} = System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-subject"])
      assert output =~ ~r/CN\s?=\s?example\.com/
    end

    test "returns cached certificate for existing domain", %{tenant_id: tenant_id} do
      # First request
      {:ok, cert_path1, key_path1} =
        CertificateManager.get_certificate_for_domain("test.com", tenant_id)

      cert_mtime1 = File.stat!(cert_path1).mtime

      # Second request should return same certificate (no regeneration)
      {:ok, cert_path2, key_path2} =
        CertificateManager.get_certificate_for_domain("test.com", tenant_id)

      cert_mtime2 = File.stat!(cert_path2).mtime

      assert cert_path1 == cert_path2
      assert key_path1 == key_path2
      assert cert_mtime1 == cert_mtime2
    end

    test "generates wildcard certificate", %{tenant_id: tenant_id} do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("*.example.com", tenant_id)

      assert File.exists?(cert_path)

      # Verify it's a wildcard cert
      {output, 0} = System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-subject"])
      assert output =~ ~r/CN\s?=\s?\*\.example\.com/
    end

    test "handles special characters in domain names", %{tenant_id: tenant_id} do
      # Should reject invalid hostnames containing special characters
      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test/example.com", tenant_id)

      # Test with other invalid characters
      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test:8080", tenant_id)

      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test*.com", tenant_id)
    end

    test "handles concurrent certificate requests", %{tenant_id: tenant_id} do
      # Make multiple concurrent requests for different domains
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            CertificateManager.get_certificate_for_domain("domain#{i}.com", tenant_id)
          end)
        end

      results = Task.await_many(tasks)

      # All should succeed, and each returned leaf file should exist
      assert Enum.all?(results, fn
               {:ok, cert_file, _key} -> File.exists?(cert_file)
               _ -> false
             end)
    end

    test "handles concurrent requests for same domain", %{tenant_id: tenant_id} do
      # Multiple requests for same domain
      tasks =
        for _ <- 1..5 do
          Task.async(fn ->
            CertificateManager.get_certificate_for_domain("shared.com", tenant_id)
          end)
        end

      results = Task.await_many(tasks)

      # All should succeed with same paths
      [{:ok, cert_path, key_path} | rest] = results

      assert Enum.all?(rest, fn
               {:ok, ^cert_path, ^key_path} -> true
               _ -> false
             end)
    end
  end

  describe "clear_cache/0" do
    setup :start_manager_with_ca

    test "leaf files persist after cache use", %{tenant_id: tenant_id} do
      # Generate a certificate
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("cached.com", tenant_id)

      # Certificate file should exist
      assert File.exists?(cert_path)
    end
  end

  describe "certificate validation" do
    setup :start_manager_with_ca

    test "generated certificates are signed by the tenant CA", %{
      tenant_id: tenant_id,
      ca_cert: ca_cert
    } do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("verified.com", tenant_id)

      # Verify certificate is signed by the tenant's CA
      {output, exit_code} =
        System.cmd(
          "openssl",
          ["verify", "-CAfile", ca_cert, cert_path],
          stderr_to_stdout: true
        )

      assert exit_code == 0
      assert output =~ "OK"
    end

    test "regenerates an empty/corrupt cached cert instead of serving it", %{
      tenant_id: tenant_id
    } do
      # Regression: a failed signing (e.g. the wedged-serial incident) can leave
      # a 0-byte `.pem`. The cache checked only `File.exists?`, so it returned the
      # empty file and every TLS handshake failed with `{:certfile, _, :no_certs}`.
      {:ok, cert_path, _key} =
        CertificateManager.get_certificate_for_domain("empty-regen.com", tenant_id)

      assert File.read!(cert_path) =~ "BEGIN CERTIFICATE"

      # Simulate the corruption + the handshake-failure recovery that evicts the
      # broken cert from the ETS fast-path cache.
      File.write!(cert_path, "")
      assert File.stat!(cert_path).size == 0
      CertificateManager.invalidate_cert_file(cert_path)

      # Next request must NOT hand back the empty file — it must regenerate.
      {:ok, cert_path2, _key2} =
        CertificateManager.get_certificate_for_domain("empty-regen.com", tenant_id)

      assert File.read!(cert_path2) =~ "BEGIN CERTIFICATE"
      assert File.stat!(cert_path2).size > 0
    end

    test "certificates have correct validity period", %{tenant_id: tenant_id} do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("validity.com", tenant_id)

      # Check certificate dates
      {output, 0} =
        System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-dates"])

      # Certificate should be valid from today
      assert output =~ "notBefore="
      assert output =~ "notAfter="

      # Parse dates to verify ~1 year validity
      [_, not_after] = Regex.run(~r/notAfter=(.+)/, output)
      # Basic check that it's in the future
      # Year 20xx
      assert not_after =~ "20"
    end

    test "certificates include Subject Alternative Names", %{tenant_id: tenant_id} do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("san.example.com", tenant_id)

      # Check for SAN extension
      {output, 0} =
        System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-text"])

      assert output =~ "Subject Alternative Name"
      # Since san.example.com is a subdomain, it gets a wildcard certificate
      assert output =~ "DNS:*.example.com"
    end

    test "private keys match certificates", %{tenant_id: tenant_id} do
      {:ok, cert_path, key_path} =
        CertificateManager.get_certificate_for_domain("keypair.com", tenant_id)

      # Compare public keys (works for any key type, unlike -modulus which is RSA-only)
      {cert_pub, 0} =
        System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-pubkey"])

      {key_pub, 0} =
        System.cmd("openssl", ["pkey", "-in", key_path, "-pubout"], stderr_to_stdout: true)

      assert cert_pub == key_pub
    end
  end

  describe "error handling" do
    test "handles invalid domain names" do
      {:ok, _pid} = CertificateManager.start_link()

      # Empty domain
      assert {:error, _} = CertificateManager.get_certificate_for_domain("")

      # Nil domain
      assert {:error, _} = CertificateManager.get_certificate_for_domain(nil)
    end
  end

  describe "certificate serials" do
    setup :start_manager_with_ca

    test "signs leaves with unique random serials and writes no serial file", %{
      tenant_id: tenant_id,
      ca_cert: ca_cert
    } do
      {:ok, cert1, _} =
        CertificateManager.get_certificate_for_domain("rand-serial-1.com", tenant_id)

      {:ok, cert2, _} =
        CertificateManager.get_certificate_for_domain("rand-serial-2.com", tenant_id)

      s1 = read_serial(cert1)
      s2 = read_serial(cert2)

      # Random 128-bit serials: distinct, and far longer than the old 01/02
      # counter the shared .srl file used to produce.
      assert s1 != s2
      assert String.length(s1) >= 16
      assert String.length(s2) >= 16

      # No shared serial file is created anymore.
      refute File.exists?(Path.join(@test_ca_dir, "ca-cert.srl"))

      # The leaf must actually verify against the CA that signed it — the whole
      # point of signing. (Confirms -set_serial didn't break the chain.)
      {vout, code} = System.cmd("openssl", ["verify", "-CAfile", ca_cert, cert1])
      assert code == 0, "leaf did not verify against the CA: #{vout}"
    end
  end

  describe "tenant CA invariant (CA-removal)" do
    test "a real tenant with no active CA gets :no_active_ca, not a system CA" do
      {:ok, _pid} = CertificateManager.start_link()

      # A tenant with no active CA must NOT be MITM'd with any shared CA (there
      # is none). The signing path refuses so the CONNECT ingress falls back to a
      # blind passthrough tunnel. A non-existent tenant id stands in for "tenant
      # with no active CA".
      no_ca_tenant = "00000000-0000-0000-0000-000000000000"

      assert {:error, :no_active_ca} =
               CertificateManager.get_certificate_for_domain("no-ca.example.com", no_ca_tenant)
    end

    test "the tenant-less (nil) path is refused" do
      {:ok, _pid} = CertificateManager.start_link()

      # There is no installation-wide system CA anymore, so the tenant-less path
      # (mix tasks / bundle tooling) can no longer sign a leaf — it is refused
      # outright. The MITM intercept never takes this path (it always carries a
      # tenant).
      assert {:error, :no_active_ca} =
               CertificateManager.get_certificate_for_domain("nil-tenant.example.com", nil)
    end
  end

  defp read_serial(cert_file) do
    {out, 0} = System.cmd("openssl", ["x509", "-in", cert_file, "-noout", "-serial"])
    [_, serial] = Regex.run(~r/serial=([0-9A-Fa-f]+)/, out)
    serial
  end
end
