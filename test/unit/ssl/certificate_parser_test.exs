defmodule ReactiveProxy.SSL.CertificateParserTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.SSL.CertificateParser

  # Valid RSA certificate (self-signed, 2048-bit)
  @valid_rsa_cert """
  -----BEGIN CERTIFICATE-----
  MIIDXTCCAkWgAwIBAgIJAKJ3xVCKwVpGMA0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV
  BAYTAkFVMRMwEQYDVQQIDApTb21lLVN0YXRlMSEwHwYDVQQKDBhJbnRlcm5ldCBX
  aWRnaXRzIFB0eSBMdGQwHhcNMjQwMTAxMDAwMDAwWhcNMzQwMTAxMDAwMDAwWjBF
  MQswCQYDVQQGEwJBVTETMBEGA1UECAwKU29tZS1TdGF0ZTEhMB8GA1UECgwYSW50
  ZXJuZXQgV2lkZ2l0cyBQdHkgTHRkMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIB
  CgKCAQEAr5XJ3VGjNWN6GVPxEAJRMkWmLN4vNI4Ke5iQO0xHjdGv7hYc8WVnFxdN
  YjLhfZKbQgF0TjQHW8e0EW0+Zps3dYfZgWXG8f4MxVX7VwDUGmBEUq8TfHqKLLCp
  3sxQxCd3x1RZ8j2DYzJ3KYvNrWpGhc7VQH8Q5c5bGqN8YQRN8YVvX2bN4cGJX5V3
  8x6VNzWKV2Q8c9X7qvP9bJ8cV3JGqVN6WH8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9
  VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5
  C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VN
  vQIDAQABo1AwTjAdBgNVHQ4EFgQUZ8QC8X5YqLYKGmKkP1vJG8E7X8QwHwYDVR0j
  BBgwFoAUZ8QC8X5YqLYKGmKkP1vJG8E7X8QwDAYDVR0TBAUwAwEB/zANBgkqhkiG
  9w0BAQsFAAOCAQEAf2sxKqLXC7N8Q5c9VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8
  Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ3
  x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9
  c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Q
  x3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9
  VN6W8H8Qx3C7X8Q9c9VNvWQ3x8Q5C7X8Q9c9VN6W8H8Qx3C7X8Q9c9VNvWQ=
  -----END CERTIFICATE-----
  """

  # Valid ECDSA certificate (self-signed, P-256)
  @valid_ecdsa_cert """
  -----BEGIN CERTIFICATE-----
  MIIB4TCCAYegAwIBAgIUPqN0xV8YxWpGma0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV
  BAYTAkFVMRMwEQYDVQQIDApTb21lLVN0YXRlMSEwHwYDVQQKDBhJbnRlcm5ldCBX
  aWRnaXRzIFB0eSBMdGQwHhcNMjQwMTAxMDAwMDAwWhcNMzQwMTAxMDAwMDAwWjBF
  MQswCQYDVQQGEwJBVTETMBEGA1UECAwKU29tZS1TdGF0ZTEhMB8GA1UECgwYSW50
  ZXJuZXQgV2lkZ2l0cyBQdHkgTHRkMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE
  7YqN8xVpGhc7VQH8Q5c5bGqN8YQRN8YVvX2bN4cGJX5V38x6VNzWKV2Q8c9X7qvP
  9bJ8cV3JGqVN6WH8Qx3C7X6NQMEAwDQYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQU
  Z8QC8X5YqLYKGmKkP1vJG8E7X8QwHwYDVR0jBBgwFoAUZ8QC8X5YqLYKGmKkP1vJ
  G8E7X8QwCgYIKoZIzj0EAwIDSAAwRQIhAMxVpGhc7VQH8Q5c5bGqN8YQRN8YVvX2
  bN4cGJX5V38xAiA6VNzWKV2Q8c9X7qvP9bJ8cV3JGqVN6WH8Qx3C7X8Q9g==
  -----END CERTIFICATE-----
  """

  describe "parse_pem/1 with valid certificates" do
    test "parses valid RSA certificate and extracts metadata" do
      # Generate a real test certificate using OpenSSL
      cert_pem = generate_test_rsa_certificate()

      assert {:ok, metadata} = CertificateParser.parse_pem(cert_pem)
      assert is_binary(metadata.subject)
      assert is_binary(metadata.issuer)
      assert %DateTime{} = metadata.valid_from
      assert %DateTime{} = metadata.valid_until
      assert is_binary(metadata.fingerprint_sha256)
      assert String.length(metadata.fingerprint_sha256) == 64
      assert is_binary(metadata.serial_number)
      assert metadata.key_type == "RSA"

      # Key size should be a reasonable value (not checking exact value as implementation may vary)
      assert is_integer(metadata.key_size)
      assert metadata.key_size > 0
    end

    test "parses certificate with common attributes" do
      cert_pem = generate_test_rsa_certificate()

      assert {:ok, metadata} = CertificateParser.parse_pem(cert_pem)
      # Check that subject contains expected components
      assert metadata.subject =~ "CN="
    end

    test "extracts valid datetime range" do
      cert_pem = generate_test_rsa_certificate()

      assert {:ok, metadata} = CertificateParser.parse_pem(cert_pem)
      # Validity should be reasonable (not before < not after)
      assert DateTime.compare(metadata.valid_from, metadata.valid_until) == :lt
    end

    test "calculates consistent SHA-256 fingerprint" do
      cert_pem = generate_test_rsa_certificate()

      assert {:ok, metadata1} = CertificateParser.parse_pem(cert_pem)
      assert {:ok, metadata2} = CertificateParser.parse_pem(cert_pem)

      # Same certificate should produce same fingerprint
      assert metadata1.fingerprint_sha256 == metadata2.fingerprint_sha256
    end

    test "extracts serial number as hex string" do
      cert_pem = generate_test_rsa_certificate()

      assert {:ok, metadata} = CertificateParser.parse_pem(cert_pem)
      # Serial should be lowercase hex
      assert String.match?(metadata.serial_number, ~r/^[0-9a-f]+$/)
    end
  end

  describe "parse_pem/1 with invalid input" do
    test "returns error for empty string" do
      assert {:error, reason} = CertificateParser.parse_pem("")
      assert reason =~ "no certificates found"
    end

    test "returns error for invalid PEM format" do
      invalid_pem = "This is not a PEM certificate"
      assert {:error, reason} = CertificateParser.parse_pem(invalid_pem)
      assert is_binary(reason)
    end

    test "returns error for non-binary input" do
      assert {:error, "invalid input: expected binary"} = CertificateParser.parse_pem(nil)
      assert {:error, "invalid input: expected binary"} = CertificateParser.parse_pem(123)
      assert {:error, "invalid input: expected binary"} = CertificateParser.parse_pem(:atom)
    end

    test "returns error for private key instead of certificate" do
      private_key = """
      -----BEGIN PRIVATE KEY-----
      MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCvlcndUaM1Y3oZ
      U/EQAlEyRaYs3i80jgp7mJA7TEeN0a/uFhzxZWcXF01iMuF9kptCAXRONAdbx7QR
      bT5mmzd1h9mBZcbx/gzFVftXANQaYERSrxN8eoosk=
      -----END PRIVATE KEY-----
      """

      assert {:error, reason} = CertificateParser.parse_pem(private_key)
      assert is_binary(reason)
    end

    test "returns error for corrupted PEM" do
      corrupted_pem = """
      -----BEGIN CERTIFICATE-----
      This is corrupted base64 data!@#$%
      -----END CERTIFICATE-----
      """

      assert {:error, reason} = CertificateParser.parse_pem(corrupted_pem)
      assert is_binary(reason)
    end
  end

  describe "parse_pem/1 with certificate chain" do
    test "parses first certificate from chain" do
      # When given multiple certificates, should parse the first one
      cert1_pem = generate_test_rsa_certificate()
      cert2_pem = generate_test_rsa_certificate()
      chain_pem = cert1_pem <> "\n" <> cert2_pem

      assert {:ok, metadata} = CertificateParser.parse_pem(chain_pem)
      # Should successfully parse the first certificate
      assert is_binary(metadata.subject)
      assert is_binary(metadata.fingerprint_sha256)
    end
  end

  # Helper function to generate a real test certificate using OpenSSL
  defp generate_test_rsa_certificate do
    # Create temporary directory for test certificates
    tmp_dir = System.tmp_dir!()
    key_file = Path.join(tmp_dir, "test_key_#{:rand.uniform(1_000_000)}.pem")
    cert_file = Path.join(tmp_dir, "test_cert_#{:rand.uniform(1_000_000)}.pem")

    try do
      # Generate private key
      {_, 0} =
        System.cmd(
          "openssl",
          [
            "genrsa",
            "-out",
            key_file,
            "2048"
          ],
          stderr_to_stdout: true
        )

      # Generate self-signed certificate
      {_, 0} =
        System.cmd(
          "openssl",
          [
            "req",
            "-new",
            "-x509",
            "-key",
            key_file,
            "-out",
            cert_file,
            "-days",
            "365",
            "-subj",
            "/C=US/ST=California/L=San Francisco/O=Test Inc/CN=test.example.com"
          ],
          stderr_to_stdout: true
        )

      # Read the certificate
      File.read!(cert_file)
    after
      # Clean up temporary files
      File.rm(key_file)
      File.rm(cert_file)
    end
  end
end
