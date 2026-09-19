defmodule ReactiveProxyWeb.CertificateControllerTest do
  # Runs against its own CertificateManager instance in its own temp directory
  # (`start_test_instance/1`) instead of the global singleton writing into the
  # real priv/ssl tree, so this can be async.
  use ReactiveProxyWeb.ConnCase, async: true
  # The active-CA lookup is a DB read performed inside SettingsCache itself, so
  # this module's isolated cache needs a sandbox connection.
  @moduletag :settings_cache_db
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SSL.{CertificateManager, TenantCaProvisioner, TenantCertificate}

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
    ca_dir = Path.join("test/tmp/ssl_controller_test", "cc-#{System.unique_integer([:positive])}")
    certs_dir = Path.join(ca_dir, "certs")
    File.mkdir_p!(certs_dir)
    on_exit(fn -> File.rm_rf!(ca_dir) end)

    {:ok, _pid} =
      CertificateManager.start_test_instance(
        ca_cert_file: Path.join(ca_dir, "ca-cert.pem"),
        ssl_certs_dir: certs_dir,
        ca_serial_file: Path.join(ca_dir, "ca-cert.srl"),
        ca_serial_backup_file: Path.join(ca_dir, "ca-cert.srl.backup")
      )

    # Create a test user and tenant using TestHelpers
    user = create_user()
    tenant = create_tenant()

    # Give the tenant its own active CA — there is no shared system CA anymore,
    # so leaf signing (domain bundle / domain cert) needs the tenant's CA.
    {:ok, _ca} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
    Settings.update_tenant_settings_sync(tenant.id, tenant)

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

    test "returns 404 for certificate belonging to different tenant", %{conn: conn, user: user} do
      # Create another tenant with a certificate
      other_tenant = create_tenant()
      {:ok, other_cert} = create_tenant_certificate(other_tenant)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{other_cert.id}/download")

      assert conn.status == 404
    end

    test "redirects when ?tenant_id= names a tenant the user cannot reach", %{
      conn: conn,
      user: user
    } do
      other_tenant = create_tenant()
      {:ok, other_cert} = create_tenant_certificate(other_tenant)

      conn =
        conn
        |> log_in_user(user)
        |> get(
          ~p"/api/certificates/tenant/#{other_cert.id}/download?tenant_id=#{other_tenant.id}"
        )

      assert redirected_to(conn) == "/settings"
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

    test "redirects a tenant the user is not a member of", %{conn: conn, user: user} do
      other_tenant = create_tenant()

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{other_tenant.id}/domain-bundle")

      # AuthorizeTenant answers an HTML request with a flash and a real 302;
      # the 403-with-a-Location this used to send was a blank page in a browser.
      assert redirected_to(conn) == "/settings"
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

    test "redirects a tenant the user is not a member of", %{conn: conn, user: user} do
      other_tenant = create_tenant()

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{other_tenant.id}/domain/example.com")

      assert redirected_to(conn) == "/settings"
    end
  end

  # The switcher sets `?tenant_id=` per browser tab without touching the user's
  # stored default, so these downloads have to follow the request's tenant. They
  # used to compare against the stored default and refuse, which meant a tab
  # switched to a second tenant got a refusal on that tenant's own certificates.
  describe "a tenant other than the user's stored default" do
    setup %{user: user, tenant: tenant} do
      second = create_tenant()
      {:ok, _ca} = TenantCaProvisioner.provision_default_ca(second.id, second.name)
      Settings.update_tenant_settings_sync(second.id, second)
      _membership = create_membership(user, second, "tenant_admin")

      # The user's default stays on the first tenant: that is the whole point.
      assert user.current_tenant_id == tenant.id

      %{second: second}
    end

    test "serves the domain bundle for the tenant the path names", %{
      conn: conn,
      user: user,
      second: second
    } do
      update_recorded_hosts(second.id, ["example.com"])

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{second.id}/domain-bundle")

      assert conn.status == 200
      assert response(conn, 200) =~ "-----BEGIN CERTIFICATE-----"
    end

    test "serves a CA certificate when ?tenant_id= names the tenant", %{
      conn: conn,
      user: user,
      second: second
    } do
      {:ok, cert} = create_tenant_certificate(second)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{cert.id}/download?tenant_id=#{second.id}")

      assert conn.status == 200
      assert response(conn, 200) =~ "-----BEGIN CERTIFICATE-----"
    end

    test "serves an individual domain certificate for that tenant", %{
      conn: conn,
      user: user,
      second: second
    } do
      domain = "secure.example.com"
      update_recorded_hosts(second.id, [domain])

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/tenant/#{second.id}/domain/#{domain}")

      assert conn.status == 200
      assert response(conn, 200) =~ "-----BEGIN CERTIFICATE-----"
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

  describe "GET /api/certificates/endpoint/download (029 amendment 4)" do
    alias ReactiveProxy.SSL.EndpointCertificateProvisioner, as: EndpointProvisioner

    test "downloads the active endpoint certificate's public PEM", %{conn: conn, user: user} do
      tmp = Path.join(System.tmp_dir!(), "endpoint_dl_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf(tmp) end)
      EndpointProvisioner.put_test_storage_dir(tmp)

      {:ok, cert} = EndpointProvisioner.ensure_provisioned(hostnames: ["localhost"])

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/endpoint/download")

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/x-pem-file"]
      assert get_resp_header(conn, "content-disposition") |> hd() =~ "attachment"
      assert conn.resp_body == cert.cert_pem
      refute conn.resp_body =~ "PRIVATE KEY"
    end

    test "404s with an explanatory error when no endpoint certificate is active", %{
      conn: conn,
      user: user
    } do
      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/certificates/endpoint/download")

      assert conn.status == 404
      assert %{"error" => error} = Jason.decode!(conn.resp_body)
      assert error =~ "SECURE_INGRESS_CERTFILE"
    end

    test "requires authentication", %{conn: conn} do
      conn = get(conn, ~p"/api/certificates/endpoint/download")
      assert conn.status in [301, 302, 401]
    end
  end
end
