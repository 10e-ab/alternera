defmodule AlterneraProxy.SSL.CertificateSubjectParsingTest do
  @moduledoc """
  The subject parser split openssl's DEFAULT output on ", ", which differs by
  build (OpenSSL 1.1 prints `C = US, O = Org`, OpenSSL 3 `C=US, O=Org`,
  LibreSSL — the `/usr/bin/openssl` on macOS — `/C=US/O=Org`) and escapes
  nothing. A real organisation like "Example, Inc." was cut at the comma and
  the truncated half stored against the certificate. The commands now ask for
  RFC 2253, which is one format everywhere and escapes its own separators.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.CertificateHelper

  setup do
    dir = Path.join(System.tmp_dir!(), "cert-subject-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp self_signed(dir, subject) do
    cert_file = Path.join(dir, "cert.pem")

    {_output, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-x509",
          "-newkey",
          "rsa:2048",
          "-nodes",
          "-keyout",
          Path.join(dir, "key.pem"),
          "-out",
          cert_file,
          "-days",
          "2",
          "-subj",
          subject
        ],
        stderr_to_stdout: true
      )

    File.read!(cert_file)
  end

  test "an organisation containing a comma survives", %{dir: dir} do
    pem = self_signed(dir, "/C=US/ST=CA/O=Example, Inc./CN=ca.example.com")

    metadata = CertificateHelper.extract_certificate_metadata(pem)

    assert metadata.subject_info["O"] == "Example, Inc."
    assert metadata.subject_info["CN"] == "ca.example.com"
    assert metadata.subject_info["C"] == "US"
    assert metadata.subject_info["ST"] == "CA"
  end

  test "a plain subject parses on every build", %{dir: dir} do
    pem = self_signed(dir, "/C=SE/O=Acme/CN=proxy.example.com")

    metadata = CertificateHelper.extract_certificate_metadata(pem)

    assert metadata.subject_info == %{"C" => "SE", "O" => "Acme", "CN" => "proxy.example.com"}
    assert metadata.issuer_info["CN"] == "proxy.example.com"
    assert %DateTime{} = metadata.valid_until
    assert is_binary(metadata.fingerprint)
  end

  test "a trailing space in a value survives", %{dir: dir} do
    # RFC 2253 writes this as `O=Acme\ ` — a backslash and a real space —
    # precisely so the space survives a trim. Trimming the value before
    # unescaping ate the space and left the backslash: "Acme\\", not "Acme ".
    pem = self_signed(dir, "/O=Acme /CN=sp.example.com")

    metadata = CertificateHelper.extract_certificate_metadata(pem)

    assert metadata.subject_info["O"] == "Acme "
    assert metadata.subject_info["CN"] == "sp.example.com"
  end

  test "an equals sign inside a value is kept whole", %{dir: dir} do
    pem = self_signed(dir, "/O=Team a=b/CN=odd.example.com")

    metadata = CertificateHelper.extract_certificate_metadata(pem)

    assert metadata.subject_info["O"] == "Team a=b"
  end
end
