defmodule ReactiveProxy.SSL.CertificateExtractorTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.SSL.CertificateExtractor

  @moduletag :integration

  describe "extract_from_host/3" do
    test "successfully extracts certificate from valid host" do
      # Extract certificate from a reliable public host
      assert {:ok, cert_info} = CertificateExtractor.extract_from_host("www.google.com", 443)

      # Verify all required fields are present
      assert is_binary(cert_info.pem)
      assert String.starts_with?(cert_info.pem, "-----BEGIN CERTIFICATE-----")
      assert is_binary(cert_info.subject)
      assert is_binary(cert_info.issuer)
      assert %DateTime{} = cert_info.valid_from
      assert %DateTime{} = cert_info.valid_until
      assert is_binary(cert_info.serial_number)
      assert is_binary(cert_info.fingerprint_sha256)
      assert cert_info.key_type in [:rsa, :ec]
      assert is_integer(cert_info.key_size)
      assert cert_info.key_size > 0
    end

    test "handles connection errors gracefully" do
      # Try to connect to a non-existent host
      assert {:error, error_msg} =
               CertificateExtractor.extract_from_host("nonexistent-host-12345.invalid", 443, 2000)

      assert is_binary(error_msg)

      assert String.contains?(error_msg, "Host not found") or
               String.contains?(error_msg, "timeout")
    end
  end
end
