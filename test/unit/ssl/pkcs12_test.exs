defmodule AlterneraProxy.SSL.Pkcs12Test do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.SSL.Pkcs12

  @passphrase "correct-horse battery stapleü"
  @wrong_passphrase "not-the-passphrase"

  setup_all do
    # The test env runs at `level: :none`, so nothing would reach capture_log.
    # A *module*-scoped level overrides the primary level for this module only,
    # which keeps the file `async: true` — unlike `Logger.configure/1`, which is
    # global and forces other files that need log assertions to run serially.
    Logger.put_module_level(Pkcs12, :error)
    on_exit(fn -> Logger.delete_module_level(Pkcs12) end)

    private_key = X509.PrivateKey.new_rsa(2048)

    # `X509.Certificate.self_signed/3` will not take a raw attribute list -
    # the subject has to be a pre-built RDNSequence.
    subject = X509.RDNSequence.new([{"CN", "pkcs12-test"}], :otp)
    certificate = X509.Certificate.self_signed(private_key, subject, validity: 1)

    %{
      certificate: certificate,
      cert_pem: X509.Certificate.to_pem(certificate),
      key_pem: X509.PrivateKey.to_pem(private_key)
    }
  end

  describe "passphrase validation" do
    test "refuses a missing passphrase", %{cert_pem: cert_pem, key_pem: key_pem} do
      log =
        capture_log(fn ->
          assert {:error, :passphrase_required} = Pkcs12.bundle(cert_pem, key_pem)
        end)

      assert log =~ "passphrase must be a non-empty string"
    end

    test "refuses a nil passphrase", %{cert_pem: cert_pem, key_pem: key_pem} do
      capture_log(fn ->
        assert {:error, :passphrase_required} =
                 Pkcs12.bundle(cert_pem, key_pem, passphrase: nil)
      end)
    end

    test "refuses an empty passphrase", %{cert_pem: cert_pem, key_pem: key_pem} do
      capture_log(fn ->
        assert {:error, :passphrase_required} = Pkcs12.bundle(cert_pem, key_pem, passphrase: "")
      end)
    end

    test "refuses a non-string passphrase without inspecting it", %{
      cert_pem: cert_pem,
      key_pem: key_pem
    } do
      log =
        capture_log(fn ->
          assert {:error, :passphrase_required} =
                   Pkcs12.bundle(cert_pem, key_pem, passphrase: ~c"charlist-secret")
        end)

      assert log =~ "a non-string value"
      refute log =~ "charlist-secret"
    end
  end

  describe "bundle/3" do
    # These need the real binary; skip cleanly where it is absent rather than
    # failing the suite.
    if System.find_executable("openssl") == nil do
      @describetag skip: "openssl executable not available on this host"
    end

    test "produces a PKCS#12 that openssl can open with the passphrase", %{
      cert_pem: cert_pem,
      key_pem: key_pem,
      certificate: certificate
    } do
      assert {:ok, der} = Pkcs12.bundle(cert_pem, key_pem, passphrase: @passphrase)
      assert is_binary(der)
      assert byte_size(der) > 0

      # PKCS#12 is a DER SEQUENCE, which always starts with tag 0x30.
      assert <<0x30, _rest::binary>> = der

      assert {output, 0} = read_back(der, @passphrase, ["-nokeys", "-clcerts"])

      assert {:ok, round_tripped} = X509.Certificate.from_pem(output)

      assert X509.Certificate.to_der(round_tripped) == X509.Certificate.to_der(certificate),
             "the certificate did not survive the PKCS#12 round-trip"
    end

    test "the bundle is actually encrypted - a wrong passphrase cannot open it", %{
      cert_pem: cert_pem,
      key_pem: key_pem
    } do
      assert {:ok, der} = Pkcs12.bundle(cert_pem, key_pem, passphrase: @passphrase)

      assert {output, status} = read_back(der, @wrong_passphrase, ["-nokeys", "-clcerts"])
      assert status != 0
      refute output =~ "BEGIN CERTIFICATE"
    end

    test "the private key is carried in the bundle", %{cert_pem: cert_pem, key_pem: key_pem} do
      assert {:ok, der} = Pkcs12.bundle(cert_pem, key_pem, passphrase: @passphrase)

      assert {output, 0} = read_back(der, @passphrase, ["-nocerts", "-nodes"])
      assert output =~ "PRIVATE KEY"
    end

    test "friendly_name is stored as the entry alias", %{cert_pem: cert_pem, key_pem: key_pem} do
      assert {:ok, der} =
               Pkcs12.bundle(cert_pem, key_pem,
                 passphrase: @passphrase,
                 friendly_name: "AlterneraProxy Access"
               )

      assert {output, 0} = read_back(der, @passphrase, ["-nokeys", "-clcerts"])
      assert output =~ "AlterneraProxy Access"
    end

    test "a bundle without a friendly name still opens", %{cert_pem: cert_pem, key_pem: key_pem} do
      assert {:ok, der} = Pkcs12.bundle(cert_pem, key_pem, passphrase: @passphrase)
      assert {_output, 0} = read_back(der, @passphrase, ["-nokeys", "-clcerts"])
    end

    test "garbage key material fails with :bundle_failed and leaks no secrets", %{
      cert_pem: cert_pem
    } do
      log =
        capture_log(fn ->
          assert {:error, :bundle_failed} =
                   Pkcs12.bundle(cert_pem, "-----BEGIN RSA PRIVATE KEY-----\nnope\n",
                     passphrase: @passphrase
                   )
        end)

      assert log =~ "openssl exited with status"
      refute log =~ @passphrase
    end

    test "a too-short timeout kills the process and reports :timeout", %{
      cert_pem: cert_pem,
      key_pem: key_pem
    } do
      log =
        capture_log(fn ->
          assert {:error, :timeout} =
                   Pkcs12.bundle(cert_pem, key_pem, passphrase: @passphrase, timeout_ms: 0)
        end)

      assert log =~ "did not finish within 0ms"

      # The port and its output must not be left behind in the mailbox.
      refute_received _anything
    end
  end

  # Reads a .p12 back through the openssl CLI. The bundle is passphrase-
  # encrypted and built from a throwaway keypair, so a temp file is fine here -
  # the no-disk rule applies to Pkcs12.bundle/3, which is what is under test.
  defp read_back(der, passphrase, args) do
    path =
      Path.join(
        System.tmp_dir!(),
        "alternera-pkcs12-test-#{System.unique_integer([:positive])}.p12"
      )

    File.write!(path, der)
    on_exit(fn -> File.rm(path) end)

    System.cmd(
      "openssl",
      ["pkcs12", "-in", path, "-passin", "env:ALTERNERA_P12_TEST_PASS"] ++ args,
      env: [{"ALTERNERA_P12_TEST_PASS", passphrase}],
      stderr_to_stdout: true
    )
  end
end
