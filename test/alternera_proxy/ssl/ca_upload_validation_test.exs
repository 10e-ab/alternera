defmodule AlterneraProxy.SSL.CaUploadValidationTest do
  @moduledoc """
  `AlterneraProxy.SSL.CaUploadValidation` against material made with `openssl`,
  the toolchain an operator's own CA comes from.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.CaUploadValidation
  alias AlterneraProxy.SSL.CertificateHelper
  alias AlterneraProxy.SSL.LeafCertificateMinter

  setup_all do
    dir = Path.join([System.tmp_dir!(), "alternera-ca-upload-test", Ash.UUID.generate()])
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, ca} = CertificateHelper.generate_ca_certificate(%{organization: "Upload Test"})
    {:ok, other} = CertificateHelper.generate_ca_certificate(%{organization: "Other"})
    {:ok, leaf} = LeafCertificateMinter.mint(["leaf.example.com"], ca.cert_pem, ca.key_pem)

    key_file = Path.join(dir, "ca-key.pem")
    File.write!(key_file, ca.key_pem)

    {:ok, dir: dir, ca: ca, other: other, leaf: leaf, key_file: key_file}
  end

  defp openssl!(args) do
    {output, 0} = System.cmd("openssl", args)
    output
  end

  test "accepts a CA with its own key, in PKCS#8 and in the traditional format", context do
    %{ca: ca, key_file: key_file} = context

    assert :ok = CaUploadValidation.validate(ca.cert_pem, ca.key_pem)

    traditional = openssl!(["rsa", "-in", key_file, "-traditional"])
    assert traditional =~ "BEGIN RSA PRIVATE KEY"
    assert :ok = CaUploadValidation.validate(ca.cert_pem, traditional)
  end

  test "accepts a CA with an EC key", %{dir: dir} do
    key_file = Path.join(dir, "ec-key.pem")
    cert_file = Path.join(dir, "ec-ca.pem")

    {_output, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30) ++
          ["-keyout", key_file, "-out", cert_file, "-subj", "/CN=EC Test CA"],
        stderr_to_stdout: true
      )

    assert :ok = CaUploadValidation.validate(File.read!(cert_file), File.read!(key_file))
  end

  test "accepts a CA without a key", %{ca: ca} do
    assert :ok = CaUploadValidation.validate(ca.cert_pem, nil)
    assert :ok = CaUploadValidation.validate(ca.cert_pem, "")
    assert :ok = CaUploadValidation.validate(ca.cert_pem, "  \n")
  end

  test "refuses a passphrase-protected key, whatever wrote it", %{ca: ca, key_file: key_file} do
    pkcs8 = openssl!(["pkcs8", "-topk8", "-in", key_file, "-passout", "pass:secret"])
    assert pkcs8 =~ "BEGIN ENCRYPTED PRIVATE KEY"
    assert {:error, :key_encrypted} = CaUploadValidation.validate(ca.cert_pem, pkcs8)

    scrypt = openssl!(["pkcs8", "-topk8", "-scrypt", "-in", key_file, "-passout", "pass:secret"])
    assert {:error, :key_encrypted} = CaUploadValidation.validate(ca.cert_pem, scrypt)

    traditional =
      openssl!(["rsa", "-in", key_file, "-traditional", "-aes256", "-passout", "pass:secret"])

    assert traditional =~ "Proc-Type: 4,ENCRYPTED"
    assert {:error, :key_encrypted} = CaUploadValidation.validate(ca.cert_pem, traditional)
  end

  test "refuses a key that is another certificate's", %{ca: ca, other: other} do
    assert {:error, :key_mismatch} = CaUploadValidation.validate(ca.cert_pem, other.key_pem)
  end

  test "refuses a key that is not a private key", %{ca: ca} do
    assert {:error, :invalid_key} = CaUploadValidation.validate(ca.cert_pem, ca.cert_pem)
    assert {:error, :invalid_key} = CaUploadValidation.validate(ca.cert_pem, "not a key")
  end

  test "refuses a certificate that is not a CA", %{leaf: leaf} do
    assert {:error, :not_a_ca} = CaUploadValidation.validate(leaf.cert_pem, leaf.key_pem)
    assert {:error, :not_a_ca} = CaUploadValidation.validate(leaf.cert_pem, nil)
  end

  test "refuses input that is not a certificate", %{ca: ca} do
    assert {:error, :invalid_certificate} = CaUploadValidation.validate("nope", ca.key_pem)
    assert {:error, :invalid_certificate} = CaUploadValidation.validate(nil, nil)
  end

  test "has a message for every reason" do
    for reason <- [:invalid_certificate, :not_a_ca, :key_encrypted, :invalid_key, :key_mismatch] do
      assert is_binary(CaUploadValidation.message(reason))
    end
  end
end
