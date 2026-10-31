defmodule AlterneraProxyWeb.ClientCertificatesTabTest do
  @moduledoc """
  Tests for the Client Certificates tab in tenant show
  (028-upstream-mtls-client, T023): upstream mTLS client identities.

  Covers: metadata list rendering incl. the expired badge, the upload form
  (with the key-password field) mapping each of the nine typed create
  errors (`AlterneraProxy.SSL.Errors.*`) to a distinct inline error
  message, the guarantee that key material is never rendered back, and
  the activate/deactivate/delete flows.

  Certificate material comes from `AlterneraProxy.Test.MtlsFixtures`
  (cached `:public_key.pkix_test_data/1` chains — note the leaf expires
  in ~7 days, so a freshly created row shows the "Expires in" warning
  badge, and the "Expired" badge is exercised by rewriting `valid_until`
  directly via the Repo, since `create` refuses already-expired leaves).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import Ecto.Query

  alias AlterneraProxy.SSL.UpstreamClientCertificate
  alias AlterneraProxy.Test.MtlsFixtures

  setup do
    unique_id = System.unique_integer([:positive])
    fx = MtlsFixtures.fixtures()
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin =
      create_user(%{
        email: "client-certs-admin-#{unique_id}@test.com",
        name: "Client Certs Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, fx: fx, tenant: tenant, admin: admin}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=client_certificates"

  defp create_cert(tenant, fx, attrs) do
    defaults = %{
      name: "client-cert-#{System.unique_integer([:positive])}",
      cert_pem: fx.client.cert_pem,
      chain_pem: fx.client.chain_pem,
      key_pem: fx.client.key_pem_plain,
      host_patterns: ["api.upstream.example", "*.upstream.example"]
    }

    UpstreamClientCertificate
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # `create` refuses expired leaves, so the "Expired" badge is exercised by
  # backdating `valid_until` directly (the resource treats upstream as the
  # authority — expiry drives a badge, never auto-deactivation).
  defp backdate_valid_until!(cert) do
    past = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

    {1, _} =
      from(c in "upstream_client_certificates", where: c.id == type(^cert.id, Ecto.UUID))
      |> AlterneraProxy.Repo.update_all(set: [valid_until: past])

    :ok
  end

  defp open_upload_modal(view) do
    view
    |> element("#new-client-certificate")
    |> render_click()
  end

  defp submit_upload(view, params) do
    defaults = %{
      "name" => "uploaded-#{System.unique_integer([:positive])}",
      "description" => "",
      "cert_pem" => "",
      "chain_pem" => "",
      "key_pem" => "",
      "key_password" => "",
      "host_patterns" => "api.upstream.example"
    }

    view
    |> form("form#client-certificate-form", %{
      "client_certificate_form" => Map.merge(defaults, params)
    })
    |> render_submit()
  end

  describe "rendering" do
    test "lists certificate metadata: name, subject, host patterns, fingerprint, badges", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      cert = create_cert(tenant, fx, %{name: "Acme Ingest 2026", description: "prod identity"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      html = render(view)

      assert html =~ "Acme Ingest 2026"
      assert html =~ "prod identity"
      assert html =~ "api.upstream.example"
      assert html =~ "*.upstream.example"
      assert html =~ cert.subject

      # Truncated fingerprint shown, full value copyable.
      assert html =~ String.slice(cert.fingerprint_sha256, 0, 16)
      assert has_element?(view, "#copy-client-fingerprint-#{cert.id}")

      # Fixture leaf expires within the warning window (~7 days).
      assert has_element?(view, "#client-cert-expiry-badge-#{cert.id}", "Expires in")

      # Active by default.
      assert has_element?(view, "#client-cert-active-badge-#{cert.id}", "Active")

      # No PEM or key material of any kind is rendered.
      refute html =~ "PRIVATE KEY"
      refute html =~ "BEGIN CERTIFICATE"
    end

    test "shows the Expired badge when valid_until is in the past", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      cert = create_cert(tenant, fx, %{name: "Stale Identity"})
      backdate_valid_until!(cert)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "#client-cert-expiry-badge-#{cert.id}", "Expired")
    end
  end

  describe "upload" do
    test "admin uploads a certificate with a plaintext key; key material is never rendered back",
         %{conn: conn, admin: admin, tenant: tenant, fx: fx} do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_upload_modal(view)
      assert has_element?(view, "form#client-certificate-form")
      assert has_element?(view, "#client-certificate-key-password")

      html =
        submit_upload(view, %{
          "name" => "Uploaded Identity",
          "cert_pem" => fx.client.cert_pem,
          "chain_pem" => fx.client.chain_pem,
          "key_pem" => fx.client.key_pem_plain,
          "host_patterns" => "eu1.ingest.example.com\n*.ingest.example.com"
        })

      assert html =~ "Uploaded Identity"
      assert html =~ "eu1.ingest.example.com"

      # Modal closed and the form reset — no PEM or key material is echoed.
      refute has_element?(view, "form#client-certificate-form")
      refute html =~ "PRIVATE KEY"
      refute html =~ "BEGIN CERTIFICATE"
    end

    test "admin uploads an encrypted key with the correct password", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_upload_modal(view)

      html =
        submit_upload(view, %{
          "name" => "Encrypted Key Identity",
          "cert_pem" => fx.client.cert_pem,
          "chain_pem" => fx.client.chain_pem,
          "key_pem" => fx.client.key_pem_traditional_encrypted,
          "key_password" => MtlsFixtures.password()
        })

      assert html =~ "Encrypted Key Identity"
      refute has_element?(view, "form#client-certificate-form")
      refute html =~ "PRIVATE KEY"
      refute html =~ MtlsFixtures.password()
    end
  end

  describe "upload errors" do
    # Each of the nine typed create errors must surface as a DISTINCT
    # user-visible message. The expected substrings below are unique to
    # one error module each (see lib/alternera_proxy/ssl/errors/), so
    # asserting them one-by-one also proves pairwise distinctness.
    test "each of the nine error codes maps to a distinct inline error", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      expired = MtlsFixtures.expired_client()

      {server_key_type, server_key_der} = fx.server.key
      server_key_entity = :public_key.der_decode(server_key_type, server_key_der)

      other_key_pem =
        :public_key.pem_encode([
          :public_key.pem_entry_encode(server_key_type, server_key_entity)
        ])

      unrelated_chain =
        :public_key.pem_encode([{:Certificate, fx.server.cert_der, :not_encrypted}])

      valid = %{
        "cert_pem" => fx.client.cert_pem,
        "chain_pem" => fx.client.chain_pem,
        "key_pem" => fx.client.key_pem_plain
      }

      cases = [
        {:invalid_pem, %{valid | "cert_pem" => "not a certificate"},
         "could not be parsed as PEM"},
        {:pem_required, %{valid | "cert_pem" => Base.encode64(:crypto.strong_rand_bytes(600))},
         "openssl pkcs12"},
        {:password_required, %{valid | "key_pem" => fx.client.key_pem_traditional_encrypted},
         "password-protected"},
        {:wrong_password,
         %{valid | "key_pem" => fx.client.key_pem_traditional_encrypted}
         |> Map.put("key_password", "definitely-wrong"), "did not decrypt"},
        {:unsupported_key_encryption,
         %{valid | "key_pem" => MtlsFixtures.scrypt_key_pem()}
         |> Map.put("key_password", MtlsFixtures.password()), "openssl pkcs8"},
        {:key_mismatch, %{valid | "key_pem" => other_key_pem}, "does not match the certificate"},
        {:certificate_expired,
         %{
           valid
           | "cert_pem" => expired.cert_pem,
             "chain_pem" => "",
             "key_pem" => expired.key_pem
         }, "already expired"},
        {:broken_chain, %{valid | "chain_pem" => unrelated_chain}, "could not be linked"},
        {:invalid_host_pattern, Map.put(valid, "host_patterns", "*."), "exact hostname"}
      ]

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_upload_modal(view)

      for {code, params, expected_message} <- cases do
        html = submit_upload(view, Map.put_new(params, "name", "err-#{code}"))

        assert html =~ expected_message,
               "expected the #{code} message (#{inspect(expected_message)}) in the rendered HTML"

        # The form stays open with the inline error shown...
        assert has_element?(view, "form#client-certificate-form")
        assert has_element?(view, "#client-certificate-form-error")

        # ...and key material is never echoed back, even on errors.
        refute html =~ "PRIVATE KEY"
        refute html =~ "definitely-wrong"
        refute html =~ MtlsFixtures.password()
      end
    end
  end

  describe "lifecycle" do
    test "deactivate and activate flip the active badge and the stored flag", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      cert = create_cert(tenant, fx, %{name: "Toggle Identity"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "#client-cert-active-badge-#{cert.id}", "Active")

      view
      |> element("#deactivate-client-certificate-#{cert.id}")
      |> render_click()

      assert has_element?(view, "#client-cert-active-badge-#{cert.id}", "Inactive")

      reloaded =
        Ash.get!(UpstreamClientCertificate, cert.id, tenant: tenant.id, authorize?: false)

      assert reloaded.active == false

      view
      |> element("#activate-client-certificate-#{cert.id}")
      |> render_click()

      assert has_element?(view, "#client-cert-active-badge-#{cert.id}", "Active")

      reloaded =
        Ash.get!(UpstreamClientCertificate, cert.id, tenant: tenant.id, authorize?: false)

      assert reloaded.active == true
    end

    test "delete removes the certificate from the list and the database", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      cert = create_cert(tenant, fx, %{name: "Deletable Identity"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert render(view) =~ "Deletable Identity"

      view
      |> element("#delete-client-certificate-#{cert.id}")
      |> render_click()

      refute render(view) =~ "Deletable Identity"

      assert {:error, %Ash.Error.Invalid{}} =
               Ash.get(UpstreamClientCertificate, cert.id, tenant: tenant.id, authorize?: false)
    end
  end

  describe "pagination" do
    test "shows ten certificates and moves the eleventh to page 2", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      certs =
        for i <- 1..11 do
          create_cert(tenant, fx, %{name: "Paged Identity #{i}"})
        end

      first = List.first(certs)
      eleventh = List.last(certs)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#client-certificates-list") == 10
      assert has_element?(view, "#client-cert-active-badge-#{first.id}")
      refute has_element?(view, "#client-cert-active-badge-#{eleventh.id}")
      assert has_element?(view, "[phx-click='certificates_page'][phx-value-page='2']")

      view
      |> element("[phx-click='certificates_page'][phx-value-page='2']")
      |> render_click()

      assert row_count(view, "#client-certificates-list") == 1
      assert has_element?(view, "#client-cert-active-badge-#{eleventh.id}")
      refute has_element?(view, "#client-cert-active-badge-#{first.id}")
    end

    test "renders no pagination control while every certificate fits on one page", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      fx: fx
    } do
      for i <- 1..3, do: create_cert(tenant, fx, %{name: "Short List Identity #{i}"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#client-certificates-list") == 3
      refute has_element?(view, "[phx-click='certificates_page']")
    end
  end

  # Row elements of an `alternera_simple_table` body, which carry
  # `data-palette-row` and hang directly off the table's id.
  defp row_count(view, table_selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{table_selector} > [data-palette-row]")
    |> Enum.count()
  end
end
