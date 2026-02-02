defmodule ReactiveProxy.SSL.CertificateExtractorTest do
  use ReactiveProxy.DataCase, async: true

  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  # Note: CaCertificate module not implemented yet - tests that use it are skipped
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

  describe "certificate saving with new schema" do
    # Skip: CaCertificate module not implemented yet
    @describetag :skip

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

      # TODO: Implement CaCertificate module
      # Save certificate (the action parses the PEM to extract metadata)
      # {:ok, saved_cert} =
      #   CaCertificate.create(
      #     tenant.id,
      #     "Google Test Certificate",
      #     cert_info.pem,
      #     authorize?: false
      #   )
      #
      # # Verify certificate was saved
      # assert saved_cert.id
      # assert saved_cert.name == "Google Test Certificate"
      # # Verify the parsed fields match what we extracted
      # assert saved_cert.subject == cert_info.subject
      #
      # # Verify we can retrieve it
      # {:ok, certs} = Ash.read(CaCertificate, authorize?: false)
      # tenant_certs = Enum.filter(certs, &(&1.tenant_id == tenant.id))
      #
      # assert length(tenant_certs) == 1
      # assert hd(tenant_certs).id == saved_cert.id
      _ = {tenant, cert_info}
      flunk("CaCertificate module not implemented")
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

      # TODO: Implement CaCertificate module
      # Save certificate (name is required, but no description field exists)
      # {:ok, saved_cert} =
      #   CaCertificate.create(
      #     tenant.id,
      #     "Certificate Without Description",
      #     cert_info.pem,
      #     authorize?: false
      #   )
      #
      # # Verify the certificate was saved correctly
      # assert saved_cert.name == "Certificate Without Description"
      # assert saved_cert.subject == cert_info.subject
      _ = {tenant, cert_info}
      flunk("CaCertificate module not implemented")
    end
  end
end
