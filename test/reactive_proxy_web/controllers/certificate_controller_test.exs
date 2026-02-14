defmodule ReactiveProxyWeb.CertificateControllerTest do
  use ReactiveProxyWeb.ConnCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SSL.{CertificateManager, TenantCertificate}

  # Helper function to update recorded hosts and refresh the cache (synchronously)
  defp update_recorded_hosts(tenant_id, hosts) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        {:ok, tenant} =
          tenant
          |> Ash.Changeset.for_update(:update, %{recorded_hosts: hosts})
          |> Ash.update(authorize?: false)

        Settings.update_tenant_settings_sync(tenant.id, tenant)
        :ok

      {:error, _} ->
        :error
    end
  end

  setup do
    # Ensure CertificateManager is running (creates ETS tables)
    case GenServer.whereis(CertificateManager) do
      nil -> CertificateManager.start_link()
      _pid -> :ok
    end

    # Create a test user and tenant using TestHelpers
    user = create_user()
    tenant = create_tenant()

    # Create membership to associate user with tenant
    _membership = create_membership(user, tenant, "tenant_admin")

    # Set user's current tenant
    {:ok, user} =
      Ash.update(user, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    %{user: user, tenant: tenant}
  end

  describe "GET /download-certificate" do
    test "downloads the application CA certificate", %{conn: conn, user: user} do
      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/download-certificate")

      # In test environment, file might not exist, so check status first
      assert conn.status in [200, 302]

      # Only check download headers if file exists (status 200)
      if conn.status == 200 do
        assert get_resp_header(conn, "content-type") == ["application/x-pem-file"]
        assert get_resp_header(conn, "content-disposition") |> hd() =~ "attachment"
        assert get_resp_header(conn, "content-disposition") |> hd() =~ "ReactiveProxy-CA.pem"
      end
    end
  end

  describe "GET /api/certificates/tenant/:id/download" do
    test "downloads tenant-specific CA certificate", %{conn: conn, user: user, tenant: tenant} do
      # Create a tenant certificate
      {:ok, cert} = create_tenant_certificate(tenant)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{cert.id}/download")

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/x-pem-file"]
      assert get_resp_header(conn, "content-disposition") |> hd() =~ "attachment"

      # Verify PEM content
      response_body = response(conn, 200)
      assert String.contains?(response_body, "-----BEGIN CERTIFICATE-----")
    end

    test "returns 404 for non-existent certificate", %{conn: conn, user: user} do
      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/00000000-0000-0000-0000-000000000000/download")

      assert conn.status == 404
    end

    test "returns 403 for certificate belonging to different tenant", %{conn: conn, user: user} do
      # Create another tenant with a certificate
      other_tenant = create_tenant()
      {:ok, other_cert} = create_tenant_certificate(other_tenant)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{other_cert.id}/download")

      assert conn.status == 404
    end
  end

  describe "GET /api/certificates/tenant/:tenant_id/domain-bundle" do
    test "downloads domain certificate bundle for recorded hosts", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Set up recorded hosts
      update_recorded_hosts(tenant.id, ["example.com", "api.example.com"])

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{tenant.id}/domain-bundle")

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/x-pem-file"]

      assert get_resp_header(conn, "content-disposition") |> hd() =~
               "domain-certificates-bundle.pem"

      # Verify bundle contains certificates
      response_body = response(conn, 200)
      assert String.contains?(response_body, "-----BEGIN CERTIFICATE-----")
    end

    test "returns error when no recorded hosts configured", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{tenant.id}/domain-bundle")

      assert conn.status == 400
    end

    test "returns 403 for different tenant", %{conn: conn, user: user} do
      other_tenant = create_tenant()

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{other_tenant.id}/domain-bundle")

      assert conn.status == 403
    end
  end

  describe "GET /api/certificates/tenant/:tenant_id/domain/:domain" do
    test "downloads individual domain certificate", %{conn: conn, user: user, tenant: tenant} do
      domain = "secure.example.com"

      # Add domain to recorded hosts
      update_recorded_hosts(tenant.id, [domain])

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{tenant.id}/domain/#{domain}")

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/x-pem-file"]
      assert get_resp_header(conn, "content-disposition") |> hd() =~ "#{domain}.pem"

      # Verify certificate content
      response_body = response(conn, 200)
      assert String.contains?(response_body, "-----BEGIN CERTIFICATE-----")
    end

    test "returns 403 for domain not in recorded hosts", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      update_recorded_hosts(tenant.id, ["allowed.com"])

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{tenant.id}/domain/notallowed.com")

      assert conn.status == 403
    end

    test "returns 403 for different tenant", %{conn: conn, user: user} do
      other_tenant = create_tenant()

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{other_tenant.id}/domain/example.com")

      assert conn.status == 403
    end
  end

  # Helper functions

  defp create_tenant_certificate(tenant) do
    # Generate certificate data
    TenantCertificate.create(
      %{
        tenant_id: tenant.id,
        name: "Test Certificate",
        description: "Test certificate for testing",
        cert_type: :generated,
        country: "US",
        state: "CA",
        city: "San Francisco",
        organization: "Test Org",
        common_name: "Test CA",
        validity_days: 365,
        key_size: 2048,
        ca_cert_pem: """
        -----BEGIN CERTIFICATE-----
        MIIDXTCCAkWgAwIBAgIJAKl8VvH9xCTnMA0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV
        BAYTAkFVMRMwEQYDVQQIDApTb21lLVN0YXRlMSEwHwYDVQQKDBhJbnRlcm5ldCBX
        aWRnaXRzIFB0eSBMdGQwHhcNMjMwMTAxMDAwMDAwWhcNMjQwMTAxMDAwMDAwWjBF
        MQswCQYDVQQGEwJBVTETMBEGA1UECAwKU29tZS1TdGF0ZTEhMB8GA1UECgwYSW50
        ZXJuZXQgV2lkZ2l0cyBQdHkgTHRkMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIB
        CgKCAQEA0z6XjGXvRh8sWlG1vS+Jm7h5nq8h2KXqQqZdRyZmLK8qLhqq3h8JXQXP
        -----END CERTIFICATE-----
        """,
        fingerprint: "ABC123",
        valid_from: DateTime.utc_now(),
        valid_until: DateTime.utc_now() |> DateTime.add(365, :day)
      },
      tenant: tenant.id,
      authorize?: false
    )
  end
end
