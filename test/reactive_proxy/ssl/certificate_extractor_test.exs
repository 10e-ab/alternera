defmodule ReactiveProxy.SSL.CertificateExtractorTest do
  use ReactiveProxy.DataCase, async: false

  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SSL.{CertificateExtractor, CaCertificate}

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

  describe "certificate saving with new schema" do
    test "successfully saves and retrieves extracted certificate" do
      # Create test tenant
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Certificate Extraction Test",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Extract certificate
      {:ok, cert_info} = CertificateExtractor.extract_from_host("www.google.com", 443)

      # Save certificate with all required fields
      {:ok, saved_cert} =
        CaCertificate.create(
          %{
            tenant_id: tenant.id,
            name: "Google Test Certificate",
            description: "Extracted from www.google.com for testing",
            cert_pem: cert_info.pem,
            subject: cert_info.subject,
            issuer: cert_info.issuer,
            valid_from: cert_info.valid_from,
            valid_until: cert_info.valid_until,
            serial_number: cert_info.serial_number,
            fingerprint_sha256: cert_info.fingerprint_sha256,
            key_type: cert_info.key_type,
            key_size: cert_info.key_size
          },
          authorize?: false
        )

      # Verify certificate was saved
      assert saved_cert.id
      assert saved_cert.name == "Google Test Certificate"
      assert saved_cert.description == "Extracted from www.google.com for testing"
      # PEM encoding may have trailing newlines, compare trimmed versions
      assert String.trim(saved_cert.cert_pem) == String.trim(cert_info.pem)
      assert saved_cert.subject == cert_info.subject

      # Verify we can retrieve it
      {:ok, certs} = Ash.read(CaCertificate, authorize?: false)
      tenant_certs = Enum.filter(certs, &(&1.tenant_id == tenant.id))

      assert length(tenant_certs) == 1
      assert hd(tenant_certs).id == saved_cert.id
    end

    test "saves certificate without description (nullable field)" do
      # Create test tenant
      tenant =
        Tenant
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Certificate Test No Description",
            ssl_verification_mode: :verify_peer,
            ssl_skip_verification_hostnames: []
          },
          authorize?: false
        )
        |> Ash.create!()

      # Extract certificate
      {:ok, cert_info} = CertificateExtractor.extract_from_host("www.google.com", 443)

      # Save certificate without description
      {:ok, saved_cert} =
        CaCertificate.create(
          %{
            tenant_id: tenant.id,
            name: "Certificate Without Description",
            cert_pem: cert_info.pem,
            subject: cert_info.subject,
            issuer: cert_info.issuer,
            valid_from: cert_info.valid_from,
            valid_until: cert_info.valid_until,
            serial_number: cert_info.serial_number,
            fingerprint_sha256: cert_info.fingerprint_sha256,
            key_type: cert_info.key_type,
            key_size: cert_info.key_size
          },
          authorize?: false
        )

      # Verify description is nil
      assert saved_cert.description == nil
      assert saved_cert.name == "Certificate Without Description"
    end
  end
end
