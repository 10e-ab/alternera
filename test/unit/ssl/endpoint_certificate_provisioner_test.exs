defmodule ReactiveProxy.SSL.EndpointCertificateProvisionerTest do
  @moduledoc """
  T044 (029 amendment 4) — contract for
  `ReactiveProxy.SSL.EndpointCertificateProvisioner`, the in-app
  generate/persist/activate/materialize pipeline for the secure
  forward-proxy listener's endpoint TLS identity. Mirrors
  `ReactiveProxy.SSL.TenantCaProvisioner`'s test shape, adapted for an
  installation-wide (no tenant) resource with a disk-materialization
  contract (`materialized_paths/0`) that
  `ReactiveProxy.Proxy.SecureIngress` (T045) will consume.

  Isolated from the real `priv/ssl/` storage dir via
  `EndpointCertificateProvisioner.put_test_storage_dir/1` (process-dict
  scoped, mirrors `CertificateManager.start_test_instance/1`'s
  isolation), so this runs `async: true` safely.
  """
  use ReactiveProxy.DataCase, async: true

  require ReactiveProxy.SSL.X509

  alias ReactiveProxy.SSL.EndpointCertificate
  alias ReactiveProxy.SSL.EndpointCertificateProvisioner, as: Provisioner
  alias ReactiveProxy.SSL.X509

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "endpoint_cert_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    # Scoped to THIS process via the process dictionary, so materialize/1 and
    # materialized_paths/0 never touch the real priv/ssl/endpoint directory.
    Provisioner.put_test_storage_dir(tmp_dir)

    %{tmp_dir: tmp_dir}
  end

  defp system, do: ReactiveProxy.SystemActor.new()

  describe "ensure_provisioned/1" do
    test "generates an active endpoint certificate with SANs covering the configured hostnames" do
      assert {:ok, cert} =
               Provisioner.ensure_provisioned(hostnames: ["proxy.example.com", "localhost"])

      assert cert.active
      assert cert.hostnames == ["proxy.example.com", "localhost"]
      assert is_binary(cert.cert_pem)
      assert cert.cert_pem =~ "BEGIN CERTIFICATE"
      # Private key is stored encrypted, never in plaintext.
      assert is_binary(cert.key_pem_encrypted)
      refute cert.key_pem_encrypted =~ "BEGIN"

      # Nothing sensitive leaks into the public cert material.
      refute cert.cert_pem =~ "PRIVATE KEY"

      [der] = X509.certificate_ders(cert.cert_pem)
      {:ok, otp_cert} = X509.decode_otp_certificate(der)

      san_dns_names = san_dns_names(otp_cert)
      assert "proxy.example.com" in san_dns_names
      assert "localhost" in san_dns_names

      # The invariant SecureIngress will rely on: an active row resolves.
      assert {:ok, active} = EndpointCertificate.get_active(actor: system())
      assert active.id == cert.id
    end

    test "key material round-trips through the Vault and matches the certificate" do
      assert {:ok, cert} = Provisioner.ensure_provisioned(hostnames: ["localhost"])

      assert {:ok, key_pem} = ReactiveProxy.Vault.safe_decrypt(cert.key_pem_encrypted)
      assert key_pem =~ "PRIVATE KEY"

      [der] = X509.certificate_ders(cert.cert_pem)
      {:ok, otp_cert} = X509.decode_otp_certificate(der)
      {:ok, private_key} = X509.decode_private_key(key_pem)

      assert X509.keys_match?(otp_cert, private_key)
    end

    test "is idempotent when an active endpoint certificate already exists" do
      assert {:ok, _cert} = Provisioner.ensure_provisioned(hostnames: ["localhost"])
      assert {:ok, :already_active} = Provisioner.ensure_provisioned(hostnames: ["localhost"])
    end
  end

  describe "materialize/1 and materialized_paths/0" do
    test "writes both cert and key files, key mode 0o600", %{tmp_dir: tmp_dir} do
      assert {:ok, cert} = Provisioner.ensure_provisioned(hostnames: ["localhost"])

      assert %{certfile: certfile, keyfile: keyfile} = Provisioner.materialized_paths()

      assert certfile == Path.join([tmp_dir, "endpoint", "endpoint.pem"])
      assert keyfile == Path.join([tmp_dir, "endpoint", "endpoint-key.pem"])

      assert File.read!(certfile) == cert.cert_pem
      assert {:ok, key_pem} = ReactiveProxy.Vault.safe_decrypt(cert.key_pem_encrypted)
      assert File.read!(keyfile) == key_pem

      assert %File.Stat{mode: mode} = File.stat!(keyfile)
      assert Bitwise.band(mode, 0o777) == 0o600
    end

    test "re-materializes when the files are missing", %{tmp_dir: _tmp_dir} do
      assert {:ok, _cert} = Provisioner.ensure_provisioned(hostnames: ["localhost"])
      assert %{certfile: certfile, keyfile: keyfile} = Provisioner.materialized_paths()

      File.rm!(certfile)
      File.rm!(keyfile)
      refute File.exists?(certfile)

      assert %{certfile: ^certfile, keyfile: ^keyfile} = Provisioner.materialized_paths()
      assert File.exists?(certfile)
      assert File.exists?(keyfile)
    end

    test "returns nil when there is no active certificate" do
      assert Provisioner.materialized_paths() == nil
    end
  end

  describe "regenerate/1" do
    test "deactivates the old certificate and activates a new one with a different fingerprint" do
      assert {:ok, original} = Provisioner.ensure_provisioned(hostnames: ["localhost"])
      assert {:ok, regenerated} = Provisioner.regenerate(hostnames: ["localhost"])

      assert regenerated.id != original.id
      assert regenerated.active
      assert regenerated.fingerprint_sha256 != original.fingerprint_sha256

      reloaded_original = Ash.get!(EndpointCertificate, original.id, actor: system())
      refute reloaded_original.active

      assert {:ok, active} = EndpointCertificate.get_active(actor: system())
      assert active.id == regenerated.id
    end
  end

  defp san_dns_names(otp_cert) do
    tbs = X509.otp_certificate(otp_cert, :tbsCertificate)
    extensions = X509.otp_tbs_certificate(tbs, :extensions)

    extensions
    |> Enum.find(fn ext -> X509.extension(ext, :extnID) == {2, 5, 29, 17} end)
    |> case do
      nil -> []
      ext -> ext |> X509.extension(:extnValue) |> Enum.filter(&match?({:dNSName, _}, &1))
    end
    |> Enum.map(fn {:dNSName, dns} -> to_string(dns) end)
  end
end
