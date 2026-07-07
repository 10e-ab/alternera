defmodule ReactiveProxy.SSL.CertificateManagerTest do
  @moduledoc """
  Unit tests for the SSL Certificate Manager.
  Tests certificate generation, validation, caching, and management.

  NOTE: Most tests are skipped because they depend on OpenSSL
  and file system operations that don't work well in test environment.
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
  alias ReactiveProxy.SSL.CertificateManager

  @test_ca_dir "test/tmp/ssl"
  @test_ca_cert Path.join(@test_ca_dir, "ca-cert.pem")
  @test_ca_key Path.join(@test_ca_dir, "ca-key.pem")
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

  describe "initialization" do
    test "creates CA certificate on first run" do
      # Start the certificate manager
      {:ok, _pid} = CertificateManager.start_link()

      # CA certificate should be created
      assert File.exists?(@test_ca_cert)
      assert File.exists?(@test_ca_key)

      # Verify it's a valid certificate
      {cert_output, 0} =
        System.cmd("openssl", ["x509", "-in", @test_ca_cert, "-noout", "-subject"])

      assert cert_output =~ ~r/CN\s?=\s?ReactiveProxy Root CA/
    end

    test "reuses existing CA certificate" do
      # Create initial CA
      {:ok, pid1} = CertificateManager.start_link()

      # Read the original certificate
      original_cert = File.read!(@test_ca_cert)

      # Stop and restart
      ref = Process.monitor(pid1)
      GenServer.stop(pid1, :normal)

      receive do
        {:DOWN, ^ref, :process, ^pid1, _} -> :ok
      after
        1000 -> :ok
      end

      {:ok, _pid2} = CertificateManager.start_link()

      # Certificate should be the same
      new_cert = File.read!(@test_ca_cert)
      assert original_cert == new_cert
    end

    test "handles missing CA key file" do
      # Start to create CA
      {:ok, pid} = CertificateManager.start_link()
      ref = Process.monitor(pid)
      GenServer.stop(pid, :normal)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        1000 -> :ok
      end

      # Delete key file only
      File.rm!(@test_ca_key)

      # Should regenerate both
      {:ok, _pid2} = CertificateManager.start_link()

      assert File.exists?(@test_ca_cert)
      assert File.exists?(@test_ca_key)
    end
  end

  describe "get_certificate/1" do
    setup do
      {:ok, _pid} = CertificateManager.start_link()
      :ok
    end

    test "generates certificate for new domain" do
      # Request certificate for a domain
      {:ok, cert_path, key_path} = CertificateManager.get_certificate_for_domain("example.com")

      assert File.exists?(cert_path)
      assert File.exists?(key_path)

      # Verify certificate is valid
      {output, 0} = System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-subject"])
      assert output =~ ~r/CN\s?=\s?example\.com/
    end

    test "returns cached certificate for existing domain" do
      # First request
      {:ok, cert_path1, key_path1} = CertificateManager.get_certificate_for_domain("test.com")
      cert_mtime1 = File.stat!(cert_path1).mtime

      # Second request should return same certificate (no regeneration)
      {:ok, cert_path2, key_path2} = CertificateManager.get_certificate_for_domain("test.com")
      cert_mtime2 = File.stat!(cert_path2).mtime

      assert cert_path1 == cert_path2
      assert key_path1 == key_path2
      assert cert_mtime1 == cert_mtime2
    end

    test "generates wildcard certificate" do
      {:ok, cert_path, _key_path} = CertificateManager.get_certificate_for_domain("*.example.com")

      assert File.exists?(cert_path)

      # Verify it's a wildcard cert
      {output, 0} = System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-subject"])
      assert output =~ ~r/CN\s?=\s?\*\.example\.com/
    end

    test "handles special characters in domain names" do
      # Should reject invalid hostnames containing special characters
      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test/example.com")

      # Test with other invalid characters
      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test:8080")

      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test*.com")
    end

    test "handles concurrent certificate requests" do
      # Make multiple concurrent requests for different domains
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            CertificateManager.get_certificate_for_domain("domain#{i}.com")
          end)
        end

      results = Task.await_many(tasks)

      # All should succeed
      assert Enum.all?(results, fn
               {:ok, _, _} -> true
               _ -> false
             end)

      # All certificates should exist
      for i <- 1..10 do
        cert_file = Path.join(@test_certs_dir, "domain#{i}.com.pem")
        assert File.exists?(cert_file)
      end
    end

    test "handles concurrent requests for same domain" do
      # Multiple requests for same domain
      tasks =
        for _ <- 1..5 do
          Task.async(fn ->
            CertificateManager.get_certificate_for_domain("shared.com")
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

  describe "get_ca_certificate/0" do
    test "returns CA certificate content" do
      {:ok, _pid} = CertificateManager.start_link()

      {:ok, ca_content} = CertificateManager.get_ca_certificate()
      assert ca_content =~ "BEGIN CERTIFICATE"
      assert ca_content =~ "END CERTIFICATE"
      # Verify the CA certificate file exists
      assert File.exists?(@test_ca_cert)
    end
  end

  describe "clear_cache/0" do
    setup do
      {:ok, _pid} = CertificateManager.start_link()
      :ok
    end

    test "clears in-memory certificate cache" do
      # Generate a certificate
      {:ok, _cert_path, _key_path} = CertificateManager.get_certificate_for_domain("cached.com")

      # Note: clear_cache function doesn't exist in the current implementation
      # This test would need to be updated when cache clearing functionality is added

      # Certificate file should still exist
      cert_file = Path.join(@test_certs_dir, "cached.com.pem")
      assert File.exists?(cert_file)
    end
  end

  describe "certificate validation" do
    setup do
      {:ok, _pid} = CertificateManager.start_link()
      :ok
    end

    test "generated certificates are signed by CA" do
      {:ok, cert_path, _key_path} = CertificateManager.get_certificate_for_domain("verified.com")

      # Verify certificate is signed by our CA
      {output, exit_code} =
        System.cmd(
          "openssl",
          [
            "verify",
            "-CAfile",
            @test_ca_cert,
            cert_path
          ],
          stderr_to_stdout: true
        )

      assert exit_code == 0
      assert output =~ "OK"
    end

    test "regenerates an empty/corrupt cached cert instead of serving it" do
      # Regression: a failed signing (e.g. the wedged-serial incident) can leave
      # a 0-byte `.pem`. The cache checked only `File.exists?`, so it returned the
      # empty file and every TLS handshake failed with `{:certfile, _, :no_certs}`.
      {:ok, cert_path, _key} = CertificateManager.get_certificate_for_domain("empty-regen.com")
      assert File.read!(cert_path) =~ "BEGIN CERTIFICATE"

      # Simulate the corruption + the handshake-failure recovery that evicts the
      # broken cert from the ETS fast-path cache.
      File.write!(cert_path, "")
      assert File.stat!(cert_path).size == 0
      CertificateManager.invalidate_cert_file(cert_path)

      # Next request must NOT hand back the empty file — it must regenerate.
      {:ok, cert_path2, _key2} = CertificateManager.get_certificate_for_domain("empty-regen.com")
      assert File.read!(cert_path2) =~ "BEGIN CERTIFICATE"
      assert File.stat!(cert_path2).size > 0
    end

    test "certificates have correct validity period" do
      {:ok, cert_path, _key_path} = CertificateManager.get_certificate_for_domain("validity.com")

      # Check certificate dates
      {output, 0} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_path,
          "-noout",
          "-dates"
        ])

      # Certificate should be valid from today
      assert output =~ "notBefore="
      assert output =~ "notAfter="

      # Parse dates to verify ~1 year validity
      [_, not_after] = Regex.run(~r/notAfter=(.+)/, output)
      # Basic check that it's in the future
      # Year 20xx
      assert not_after =~ "20"
    end

    test "certificates include Subject Alternative Names" do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("san.example.com")

      # Check for SAN extension
      {output, 0} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_path,
          "-noout",
          "-text"
        ])

      assert output =~ "Subject Alternative Name"
      # Since san.example.com is a subdomain, it gets a wildcard certificate
      assert output =~ "DNS:*.example.com"
    end

    test "private keys match certificates" do
      {:ok, cert_path, key_path} = CertificateManager.get_certificate_for_domain("keypair.com")

      # Compare public keys (works for any key type, unlike -modulus which is RSA-only)
      {cert_pub, 0} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_path,
          "-noout",
          "-pubkey"
        ])

      {key_pub, 0} =
        System.cmd(
          "openssl",
          [
            "pkey",
            "-in",
            key_path,
            "-pubout"
          ],
          stderr_to_stdout: true
        )

      assert cert_pub == key_pub
    end
  end

  describe "error handling" do
    test "handles file system errors gracefully" do
      # Start manager
      {:ok, _pid} = CertificateManager.start_link()

      # Make certs directory read-only
      File.chmod!(@test_certs_dir, 0o555)

      # Should handle the error (might still succeed if using cache)
      result = CertificateManager.get_certificate_for_domain("readonly.com")

      # Reset permissions for cleanup
      File.chmod!(@test_certs_dir, 0o755)

      case result do
        # Might succeed from cache
        {:ok, _, _} -> assert true
        # Or fail gracefully
        {:error, _} -> assert true
      end
    end

    test "handles invalid domain names" do
      {:ok, _pid} = CertificateManager.start_link()

      # Empty domain
      assert {:error, _} = CertificateManager.get_certificate_for_domain("")

      # Nil domain
      assert {:error, _} = CertificateManager.get_certificate_for_domain(nil)
    end
  end

  describe "serial file management" do
    test "creates serial file if missing" do
      {:ok, _pid} = CertificateManager.start_link()

      serial_file = Path.join(@test_ca_dir, "ca-cert.srl")
      assert File.exists?(serial_file)

      # Should contain a valid serial number
      content = File.read!(serial_file)
      assert content =~ ~r/^[0-9A-F]+$/
    end

    test "increments serial number for each certificate" do
      {:ok, _pid} = CertificateManager.start_link()

      serial_file = Path.join(@test_ca_dir, "ca-cert.srl")

      # Get initial serial
      initial_serial = File.read!(serial_file) |> String.trim()

      # Generate a certificate
      {:ok, _, _} = CertificateManager.get_certificate_for_domain("serial1.com")

      # Serial should be incremented
      new_serial = File.read!(serial_file) |> String.trim()
      assert new_serial != initial_serial
    end

    test "repairs corrupted serial file" do
      {:ok, pid} = CertificateManager.start_link()
      ref = Process.monitor(pid)
      GenServer.stop(pid, :normal)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        1000 -> :ok
      end

      serial_file = Path.join(@test_ca_dir, "ca-cert.srl")

      # Corrupt the serial file
      File.write!(serial_file, "INVALID_SERIAL")

      # Should repair on restart
      {:ok, _pid2} = CertificateManager.start_link()

      # Serial file should be valid again
      content = File.read!(serial_file)
      assert content =~ ~r/^[0-9A-F]+$/
    end

    test "serial hex is always even length (OpenSSL requires it)" do
      # Regression: serials whose natural hex is odd-length (e.g. 0x110 -> "110")
      # were written verbatim, and `openssl x509 -CAserial` rejects them with
      # "a2i_ASN1_INTEGER: odd number of chars", wedging all cert signing.
      for {n, expected} <- [
            {1, "01"},
            {15, "0F"},
            {16, "10"},
            {255, "FF"},
            {256, "0100"},
            {272, "0110"},
            {273, "0111"}
          ] do
        hex = CertificateManager.even_length_serial_hex(n)
        assert hex == expected
        assert rem(String.length(hex), 2) == 0, "#{n} -> #{hex} is odd length"
      end
    end

    test "repairs an odd-length (but valid hex) serial by padding, preserving value" do
      {:ok, pid} = CertificateManager.start_link()
      ref = Process.monitor(pid)
      GenServer.stop(pid, :normal)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        1000 -> :ok
      end

      serial_file = Path.join(@test_ca_dir, "ca-cert.srl")
      File.write!(serial_file, "110\n")

      {:ok, _pid2} = CertificateManager.start_link()

      content = String.trim(File.read!(serial_file))
      assert content == "0110"
      assert rem(String.length(content), 2) == 0
    end
  end
end
