defmodule ReactiveProxyWeb.ServerCertificatesTabTest do
  @moduledoc """
  Tests for the Server Certificates section of the Reverse Sites tab in tenant
  show (026-reverse-proxy-support, T031): metadata rendering with expiry badges,
  license gating (hidden on the free tier unless rows are left to delete,
  FR-030), upload happy path with the guarantee that PEM/key material is never
  rendered back, invalid-PEM error surfacing, and the delete-while-in-use
  refusal.

  Certificate material is generated with `:public_key.pkix_test_data/1`
  (same approach as server_certificates_api_test.exs), no external fixtures.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.ReverseSite
  alias ReactiveProxy.SSL.ServerCertificate
  alias ReactiveProxy.SSL.TenantCaProvisioner

  setup_all do
    valid = generate_cert_suite(hostnames: ["api.acme.example"], days: 365)
    soon = generate_cert_suite(hostnames: ["soon.acme.example"], days: 10)

    {:ok, valid_suite: valid, soon_suite: soon}
  end

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "server-certs-admin-#{unique_id}@test.com",
        name: "Server Certs Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin}
  end

  # Server certificates render as a section of the Reverse Sites tab.
  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=reverse_sites"

  defp create_cert(tenant, suite, attrs) do
    defaults = %{
      name: "cert-#{System.unique_integer([:positive])}",
      cert_pem: suite.cert_pem,
      chain_pem: suite.chain_pem,
      key_pem: suite.key_pem
    }

    ServerCertificate
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Scoped to this test process (and anything it spawns) rather than the global
  # app env, so the module can stay async. Dies with the test process.
  defp put_reverse_proxy_feature(enabled) do
    global = Application.get_env(:reactive_proxy, :features, %{})

    ReactiveProxy.Licensing.put_test_override(
      :features,
      Map.put(global, :reverse_proxy, enabled)
    )
  end

  describe "rendering" do
    test "lists certificate metadata: name, subjects, expiry badge, fingerprint", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      cert = create_cert(tenant, suite, %{name: "Api Cert 2026"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      html = render(view)

      assert html =~ "Api Cert 2026"
      assert html =~ "api.acme.example"

      # Fresh 365-day cert: green "Valid" badge.
      assert has_element?(view, "#expiry-badge-#{cert.id}", "Valid")

      # Truncated fingerprint shown, full value copyable.
      assert html =~ String.slice(cert.fingerprint_sha256, 0, 16)
      assert has_element?(view, "#copy-fingerprint-#{cert.id}")

      # No PEM material of any kind is rendered.
      refute html =~ "BEGIN CERTIFICATE"
      refute html =~ "PRIVATE KEY"
    end

    test "shows an expiry warning badge when the certificate expires within 30 days", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      soon_suite: suite
    } do
      cert = create_cert(tenant, suite, %{name: "Expiring Cert"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "#expiry-badge-#{cert.id}", "Expires in")
    end
  end

  describe "license gating (FR-030)" do
    test "with a certificate left, the section stays in delete-only mode", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      # A server certificate blocks deleting the tenant, so it must stay
      # deletable after the licence lapses: see
      # tenant_show/reverse_sites_delete_only_test.exs for the full contract.
      cert = create_cert(tenant, suite, %{name: "Existing Cert"})
      put_reverse_proxy_feature(false)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "button[data-tab-item]", "Reverse Sites")
      assert has_element?(view, "#server-certificates-list", "Existing Cert")
      assert has_element?(view, "#delete-certificate-#{cert.id}")
      refute has_element?(view, "#new-server-certificate")
      refute has_element?(view, "#generate-server-certificate")
    end
  end

  describe "upload" do
    test "admin uploads a certificate; key material is never rendered back", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-server-certificate")
      |> render_click()

      html =
        view
        |> form("form#server-certificate-form", %{
          "certificate_form" => %{
            "name" => "Uploaded Cert",
            "cert_pem" => suite.cert_pem,
            "chain_pem" => suite.chain_pem,
            "key_pem" => suite.key_pem
          }
        })
        |> render_submit()

      assert html =~ "Uploaded Cert"
      assert html =~ "api.acme.example"

      # Modal closed and the form reset — no PEM or key material is echoed.
      refute has_element?(view, "form#server-certificate-form")
      refute html =~ "PRIVATE KEY"
      refute html =~ "BEGIN CERTIFICATE"
    end

    test "an upload refreshes the sibling site form's certificate dropdown", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-server-certificate")
      |> render_click()

      view
      |> form("form#server-certificate-form", %{
        "certificate_form" => %{
          "name" => "Fresh Cert",
          "cert_pem" => suite.cert_pem,
          "chain_pem" => suite.chain_pem,
          "key_pem" => suite.key_pem
        }
      })
      |> render_submit()

      # The site form is rendered by ReverseSitesTab, which only reloads
      # certificates on a tenant change — the parent send_update is what makes
      # the just-uploaded certificate selectable without a page reload.
      view
      |> element("#new-reverse-site")
      |> render_click()

      assert has_element?(
               view,
               "form#reverse-site-form select[name='site_form[server_certificate_id]'] option",
               "Fresh Cert"
             )
    end

    test "invalid PEM surfaces the parse error and keeps the form open", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-server-certificate")
      |> render_click()

      html =
        view
        |> form("form#server-certificate-form", %{
          "certificate_form" => %{
            "name" => "Broken Cert",
            "cert_pem" => "this is definitely not a certificate PEM",
            "chain_pem" => "",
            "key_pem" => suite.key_pem
          }
        })
        |> render_submit()

      assert html =~ "could not be parsed as PEM"
      assert has_element?(view, "form#server-certificate-form")
    end
  end

  describe "generate from tenant CA" do
    setup %{tenant: tenant} do
      # Tenant creation only auto-provisions a CA outside the SQL sandbox
      # (see Accounts.Changes.GenerateTenantCa), so tests provision one
      # explicitly. provision_default_ca/2 persists it *active*.
      assert {:ok, _ca} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
      :ok
    end

    test "the generate form renders with the trust caveat", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "#generate-server-certificate")

      html =
        view
        |> element("#generate-server-certificate")
        |> render_click()

      assert has_element?(view, "form#generate-certificate-form")
      assert has_element?(view, "#generate-certificate-trust-note")
      # An active CA exists, so the "no CA" warning must not be shown.
      refute has_element?(view, "#generate-certificate-no-ca-note")
      assert html =~ "only trusted by clients that already trust that CA"
    end

    test "generating from the tenant CA lists the certificate with a Tenant CA badge", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#generate-server-certificate")
      |> render_click()

      html =
        view
        |> form("form#generate-certificate-form", %{
          "generate_form" => %{
            "name" => "Generated Cert",
            "subjects" => "internal.acme.example\n*.internal.acme.example",
            "validity_days" => "30"
          }
        })
        |> render_submit()

      assert html =~ "Generated Cert"
      assert html =~ "internal.acme.example"
      refute has_element?(view, "form#generate-certificate-form")

      cert =
        ServerCertificate
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Enum.find(&(&1.name == "Generated Cert"))

      # The requested validity can be capped, so the toast names the real expiry.
      assert_push_event(view, "notification", %{type: "success", message: message})
      assert message =~ "valid until " <> Calendar.strftime(cert.not_after, "%Y-%m-%d")

      assert cert.source == :tenant_ca
      assert "internal.acme.example" in cert.subjects
      assert has_element?(view, "#source-badge-#{cert.id}", "Tenant CA")

      # No PEM or key material is ever rendered back.
      refute html =~ "PRIVATE KEY"
      refute html =~ "BEGIN CERTIFICATE"
    end

    test "uploaded certificates render an Uploaded source badge", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      cert = create_cert(tenant, suite, %{name: "Uploaded Source Cert"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "#source-badge-#{cert.id}", "Uploaded")
    end

    test "an invalid subject surfaces the backend error and keeps the form open", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#generate-server-certificate")
      |> render_click()

      html =
        view
        |> form("form#generate-certificate-form", %{
          "generate_form" => %{
            "name" => "Bad Subject Cert",
            "subjects" => "not a hostname!",
            "validity_days" => ""
          }
        })
        |> render_submit()

      assert html =~ "is not a valid certificate subject"
      assert has_element?(view, "form#generate-certificate-form")
    end
  end

  describe "generate gating" do
    test "the generate control is hidden when :reverse_proxy is not licensed", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      put_reverse_proxy_feature(false)

      conn = log_in_user(conn, admin)

      # No rows and no licence: the tab is hidden, its URL lands on the
      # default tab, and the generate control and its modal are not rendered.
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, tab_path(tenant))
      {:ok, view, _html} = live(conn, to)

      refute has_element?(view, "#generate-server-certificate")
      refute has_element?(view, "form#generate-certificate-form")
    end

    test "the modal warns when the tenant has no active CA", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#generate-server-certificate")
      |> render_click()

      assert has_element?(view, "#generate-certificate-no-ca-note")
    end
  end

  describe "delete" do
    test "delete is refused with an in-use error while a site references the certificate", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      cert = create_cert(tenant, suite, %{name: "In Use Cert"})

      ReverseSite
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Referencing Site",
          hostnames: ["in-use-#{System.unique_integer([:positive])}.rp-test.example"],
          upstream_scheme: :http,
          upstream_host: "10.0.0.12",
          upstream_port: 8080,
          server_certificate_id: cert.id
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#delete-certificate-#{cert.id}")
      |> render_click()

      assert has_element?(view, "#server-certificates-error")
      assert render(view) =~ "still referenced by a reverse site"

      # Certificate is still listed.
      assert render(view) =~ "In Use Cert"
      assert Ash.get!(ServerCertificate, cert.id, tenant: tenant.id, authorize?: false)
    end

    test "delete succeeds for an unreferenced certificate", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      cert = create_cert(tenant, suite, %{name: "Deletable Cert"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#delete-certificate-#{cert.id}")
      |> render_click()

      refute render(view) =~ "Deletable Cert"

      assert {:error, %Ash.Error.Invalid{}} =
               Ash.get(ServerCertificate, cert.id, tenant: tenant.id, authorize?: false)
    end
  end

  # ---------------------------------------------------------------------------
  # Certificate generation (mirrors server_certificates_api_test.exs)
  # ---------------------------------------------------------------------------

  defp generate_cert_suite(opts) do
    today = Date.utc_today()
    days = Keyword.fetch!(opts, :days)
    # Start YESTERDAY, not today: `pkix_test_data` stamps a bare date tuple at
    # 13:00:00 UTC, so a window opening "today" leaves the certificate
    # not-yet-valid for every run before 13:00 UTC — and the create action
    # refuses one of those. Same trap `MtlsFixtures.stranger_client/0`
    # documents.
    validity = {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, days))}
    hostnames = Keyword.fetch!(opts, :hostnames)

    san = Enum.map(hostnames, fn hostname -> {:dNSName, String.to_charlist(hostname)} end)

    suite =
      :public_key.pkix_test_data(%{
        root: [{:key, {:rsa, 2048, 65_537}}],
        peer: [
          {:key, {:rsa, 2048, 65_537}},
          {:validity, validity},
          {:extensions, [{:Extension, {2, 5, 29, 17}, false, san}]}
        ]
      })

    {key_type, key_der} = suite[:key]

    %{
      cert_pem: :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}]),
      chain_pem:
        suite[:cacerts]
        |> Enum.map(fn der -> {:Certificate, der, :not_encrypted} end)
        |> :public_key.pem_encode(),
      key_pem: :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
    }
  end

  # Row elements of a `reactive_simple_table` body, which carry
  # `data-palette-row` and hang directly off the table's id.
  defp row_count(view, table_selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{table_selector} > [data-palette-row]")
    |> Enum.count()
  end

  describe "pagination" do
    test "shows ten certificates and moves the eleventh to page 2", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      certs =
        for i <- 1..11 do
          create_cert(tenant, suite, %{name: "Paged Cert #{i}"})
        end

      first = List.first(certs)
      eleventh = List.last(certs)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#server-certificates-list") == 10
      assert has_element?(view, "#delete-certificate-#{first.id}")
      refute has_element?(view, "#delete-certificate-#{eleventh.id}")
      assert has_element?(view, "[phx-click='certificates_page'][phx-value-page='2']")

      view
      |> element("[phx-click='certificates_page'][phx-value-page='2']")
      |> render_click()

      assert row_count(view, "#server-certificates-list") == 1
      assert has_element?(view, "#delete-certificate-#{eleventh.id}")
      refute has_element?(view, "#delete-certificate-#{first.id}")
    end

    test "renders no pagination control while every certificate fits on one page", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      valid_suite: suite
    } do
      for i <- 1..3, do: create_cert(tenant, suite, %{name: "Short List Cert #{i}"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#server-certificates-list") == 3
      refute has_element?(view, "[phx-click='certificates_page']")
    end
  end
end
