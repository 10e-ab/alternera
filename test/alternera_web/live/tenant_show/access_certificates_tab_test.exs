defmodule AlterneraWeb.AccessCertificatesTabTest do
  @moduledoc """
  T005 — Tests for the Access Certificates section of the Proxy Users tab in
  tenant show (029-secure-forward-proxy): registered proxy client certificates
  that authenticate CLIENTS to the proxy's TLS listener (public cert only — no
  private key is ever uploaded, stored, or rendered).

  Contract: specs/029-secure-forward-proxy/contracts/proxy_client_certificates_api.md
  (LiveView section). Renders as a section below the user list in the `proxy`
  tab (T042, following the Server Certificates / Reverse Sites precedent).

  Covers: list rendering (name, proxy user, truncated fingerprint, validity,
  active badge), the create modal (name/description/proxy-user select/cert PEM
  textarea — and NO key or password fields anywhere), activate/deactivate/
  delete row actions, the < 30-day expiry warning badge, and the
  `:secure_ingress` license gate (server_certificates_tab precedent).

  Certificate material comes from `Alternera.Test.MtlsFixtures`
  (`stranger_client/0` has explicit 90-day validity — safely outside the
  30-day warning window) plus a locally generated ~10-day cert for the
  expiry-warning case. The locally generated certificates are only
  registered and listed, never presented in a handshake, so they use P-256
  keys: `pkix_test_data` makes an RSA-2048 pair in about 50 ms of CPU, a
  P-256 pair in well under 1 ms, and pagination registers eleven.

  Written TDD-first (RED): fails until the 029 implementation adds
  `SSL.ProxyClientCertificate` and the `access_certificates` tab component.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  require Ash.Query

  alias Alternera.SSL.ProxyClientCertificate
  alias Alternera.Test.MtlsFixtures

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()
    proxy_user = create_proxy_user(tenant, %{display_name: "Cert Holder #{unique_id}"})

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin =
      create_user(%{
        email: "access-certs-admin-#{unique_id}@test.com",
        name: "Access Certs Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, proxy_user: proxy_user}
  end

  # Access certificates render as a section of the Proxy Users tab.
  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=proxy"

  # Direct-to-resource registration; the cert material defaults to the
  # stranger_client fixture (explicit 90-day validity — no expiry warning).
  defp register_cert(tenant, proxy_user, attrs) do
    defaults = %{
      name: "access-cert-#{System.unique_integer([:positive])}",
      cert_pem: MtlsFixtures.stranger_client().cert_pem,
      proxy_user_id: proxy_user.id
    }

    ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A cert expiring within the 30-day warning window (~10 days). It is only
  # registered and listed, never used in a handshake, so P-256 keys do
  # (the shared fixtures are RSA because they handshake).
  defp short_lived_cert_pem, do: generated_cert_pem(10)

  # A leaf valid from today for `days`, under a root of its own: P-256 keys,
  # which `pkix_test_data` makes in well under 1 ms against about 50 ms for
  # an RSA-2048 pair.
  defp generated_cert_pem(days) do
    today = Date.utc_today()
    validity = {Date.to_erl(today), Date.to_erl(Date.add(today, days))}
    key = {:key, {:namedCurve, :secp256r1}}

    suite = :public_key.pkix_test_data(%{root: [key], peer: [key, {:validity, validity}]})

    :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}])
  end

  # Scoped to this test process (and anything it spawns) rather than the
  # global app env, so the module can stay async. Dies with the test process.
  defp put_secure_ingress_feature(enabled) do
    global = Application.get_env(:alternera, :features, %{})

    Alternera.Licensing.put_test_override(
      :features,
      Map.put(global, :secure_ingress, enabled)
    )
  end

  defp open_create_modal(view) do
    view
    |> element("#new-access-certificate")
    |> render_click()
  end

  defp open_generate_modal(view) do
    view
    |> element("#generate-access-certificate")
    |> render_click()
  end

  defp submit_generate(view, params) do
    defaults = %{
      "name" => "generated-#{System.unique_integer([:positive])}",
      "description" => "",
      "proxy_user_id" => "",
      "validity_days" => "365"
    }

    view
    |> form("form#generate-access-certificate-form", %{
      "generate_access_certificate_form" => Map.merge(defaults, params)
    })
    |> render_submit()
  end

  defp submit_create(view, params) do
    defaults = %{
      "name" => "registered-#{System.unique_integer([:positive])}",
      "description" => "",
      "cert_pem" => "",
      "proxy_user_id" => ""
    }

    view
    |> form("form#access-certificate-form", %{
      "access_certificate_form" => Map.merge(defaults, params)
    })
    |> render_submit()
  end

  describe "rendering" do
    test "lists registered certs: name, proxy user, truncated fingerprint, validity, active badge",
         %{conn: conn, admin: admin, tenant: tenant, proxy_user: proxy_user} do
      cert = register_cert(tenant, proxy_user, %{name: "Acme Access 2026", description: "prod"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      html = render(view)

      # No tab of its own anymore — the section renders inside the Proxy
      # Users tab.
      refute has_element?(view, "button[data-tab-item]", "Access Certificates")
      assert has_element?(view, "#access-certificates-list")

      assert html =~ "Acme Access 2026"
      assert html =~ "prod"

      # The bound proxy user is shown by display name.
      assert html =~ proxy_user.display_name

      # Truncated fingerprint shown (lowercase hex).
      assert html =~ String.slice(cert.fingerprint_sha256, 0, 16)

      # Validity dates rendered.
      assert has_element?(
               view,
               "#access-cert-validity-#{cert.id}",
               Integer.to_string(cert.valid_until.year)
             )

      # Active by default.
      assert has_element?(view, "#access-cert-active-badge-#{cert.id}", "Active")

      # 90-day fixture: no expiry warning.
      refute has_element?(view, "#access-cert-expiry-badge-#{cert.id}", "Expires in")

      # No PEM material of any kind is rendered.
      refute html =~ "BEGIN CERTIFICATE"
      refute html =~ "PRIVATE KEY"
    end

    test "shows an expiry warning badge for a cert expiring within 30 days", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      cert =
        register_cert(tenant, proxy_user, %{
          name: "Expiring Access Cert",
          cert_pem: short_lived_cert_pem()
        })

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "#access-cert-expiry-badge-#{cert.id}", "Expires in")
    end
  end

  describe "create modal" do
    test "form has name, description, proxy-user select, cert PEM textarea — and NO key fields",
         %{conn: conn, admin: admin, tenant: tenant, proxy_user: proxy_user} do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_create_modal(view)

      assert has_element?(view, "form#access-certificate-form")

      assert has_element?(
               view,
               "form#access-certificate-form [name='access_certificate_form[name]']"
             )

      assert has_element?(
               view,
               "form#access-certificate-form [name='access_certificate_form[description]']"
             )

      # Proxy-user select offers the tenant's proxy users.
      assert has_element?(
               view,
               "form#access-certificate-form select[name='access_certificate_form[proxy_user_id]'] option",
               proxy_user.display_name
             )

      assert has_element?(
               view,
               "form#access-certificate-form textarea[name='access_certificate_form[cert_pem]']"
             )

      # Public cert only — the form must not have key or password inputs of
      # any kind, anywhere in its HTML.
      form_html = view |> element("form#access-certificate-form") |> render()
      refute form_html =~ "key_pem"
      refute form_html =~ "key_password"
      refute has_element?(view, "form#access-certificate-form input[type='password']")
    end

    test "successful create shows the new row; no PEM is echoed back", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_create_modal(view)

      html =
        submit_create(view, %{
          "name" => "Registered Access Cert",
          "description" => "partner integration",
          "cert_pem" => MtlsFixtures.fixtures().client.cert_pem,
          "proxy_user_id" => proxy_user.id
        })

      assert html =~ "Registered Access Cert"
      assert html =~ proxy_user.display_name

      # Modal closed and the form reset — no PEM material is echoed.
      refute has_element?(view, "form#access-certificate-form")
      refute html =~ "BEGIN CERTIFICATE"
      refute html =~ "PRIVATE KEY"
    end

    test "registering a certificate refreshes the sibling user row's cert indicator", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      # Wait for the async user rows, then confirm the indicator is absent —
      # this user has no registered certificate yet.
      assert_eventually(fn ->
        assert has_element?(view, "#edit-proxy-user-#{proxy_user.id}")
      end)

      refute has_element?(view, "#proxy-user-cert-indicator-#{proxy_user.id}")

      open_create_modal(view)

      submit_create(view, %{
        "name" => "Indicator Sync Cert",
        "cert_pem" => MtlsFixtures.fixtures().client.cert_pem,
        "proxy_user_id" => proxy_user.id
      })

      # The user rows are rendered by ProxyUsersTab, which only reloads on a
      # tenant change — the parent send_update (reload_proxy_users: true) is
      # what makes the cert-count indicator appear WITHOUT a remount. The
      # reload rides the tab's async Task loader, so poll.
      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-cert-indicator-#{proxy_user.id}", "1 cert")
      end)
    end
  end

  describe "generate flow" do
    test "happy path: submit shows the one-time reveal with both PEMs, then close clears the key",
         %{conn: conn, admin: admin, tenant: tenant} do
      cert_user =
        create_proxy_user(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_generate_modal(view)
      assert has_element?(view, "form#generate-access-certificate-form")

      submit_generate(view, %{
        "name" => "Generated Access Cert",
        "description" => "minted server-side",
        "proxy_user_id" => cert_user.id
      })

      # Form modal closed, one-time reveal open.
      refute has_element?(view, "form#generate-access-certificate-form")
      assert has_element?(view, "#generated-access-certificate-reveal")

      # Certificate PEM in its readonly textarea.
      cert_html = view |> element("#generated-cert-pem") |> render()
      assert cert_html =~ "-----BEGIN CERTIFICATE-----"

      # Private key PEM in its readonly textarea — an actual private key.
      key_html = view |> element("#generated-key-pem") |> render()
      assert key_html =~ "-----BEGIN"
      assert key_html =~ "PRIVATE KEY-----"

      # The new certificate appears in the list.
      assert has_element?(view, "#access-certificates-list", "Generated Access Cert")

      # Persisted (cert only — the resource has no key column).
      [stored] =
        ProxyClientCertificate
        |> Ash.Query.filter(name == "Generated Access Cert")
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      assert stored.proxy_user_id == cert_user.id
      assert stored.cert_pem =~ "BEGIN CERTIFICATE"

      # Close the reveal: the modal is gone and the key is gone from the
      # socket — no PEM material of any kind renders anywhere.
      view
      |> element("#close-generated-access-certificate")
      |> render_click()

      refute has_element?(view, "#generated-access-certificate-reveal")

      html = render(view)
      refute html =~ "PRIVATE KEY"
      refute html =~ "BEGIN CERTIFICATE"
    end

    test "offers a PKCS#12 download whose bytes really are the generated identity", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # The key exists only during this one reveal, so the .p12 has to be
      # built here or never. Assert on the actual bytes pushed to the browser,
      # not merely that a button rendered.
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_generate_modal(view)

      submit_generate(view, %{
        "name" => "Keystore Cert",
        "proxy_user_id" => "",
        "p12_passphrase" => "hunter2"
      })

      assert has_element?(view, "#generated-access-certificate-reveal")
      assert has_element?(view, "#download-generated-p12")

      # The passphrase we chose is echoed for the import step.
      assert view |> element("#generated-p12-passphrase") |> render() =~ "hunter2"

      view |> element("#download-generated-p12") |> render_click()

      assert_push_event(view, "download", %{
        filename: "keystore-cert.p12",
        content_type: "application/x-pkcs12",
        content: base64
      })

      der = Base.decode64!(base64)
      path = Path.join(System.tmp_dir!(), "reveal_#{System.unique_integer([:positive])}.p12")
      File.write!(path, der)
      on_exit(fn -> File.rm(path) end)

      {out, 0} =
        System.cmd(
          "openssl",
          ["pkcs12", "-in", path, "-passin", "pass:hunter2", "-nokeys", "-clcerts"],
          stderr_to_stdout: true
        )

      assert out =~ "BEGIN CERTIFICATE",
             "the downloaded .p12 must open with the shown passphrase and contain the certificate"

      # And it is genuinely protected.
      assert {_, code} =
               System.cmd("openssl", ["pkcs12", "-in", path, "-passin", "pass:wrong", "-nokeys"],
                 stderr_to_stdout: true
               )

      assert code != 0, "the .p12 must not open with the wrong passphrase"
    end

    test "says whether the PKCS#12 passphrase was chosen or generated", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # A minted passphrase is a secret the operator has never seen and will
      # not see again; one they typed, they already know. Only the first case
      # should shout "shown ONCE".
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_generate_modal(view)
      submit_generate(view, %{"name" => "Minted Pass", "proxy_user_id" => ""})

      # Assert the marker ELEMENT, not a literal phrase — the "shown once"
      # emphasis is its own span, so the words are split across markup.
      assert has_element?(view, "#generated-p12-passphrase-once")
      assert render(view) =~ "this one was generated"

      view |> element("#close-generated-access-certificate") |> render_click()

      open_generate_modal(view)

      submit_generate(view, %{
        "name" => "Chosen Pass",
        "proxy_user_id" => "",
        "p12_passphrase" => "my-own-secret"
      })

      chosen = render(view)
      assert chosen =~ "my-own-secret"
      assert chosen =~ "The passphrase you chose"

      refute has_element?(view, "#generated-p12-passphrase-once"),
             "a passphrase the operator typed must not be described as generated"
    end

    test "a generated certificate can be left unassigned", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_generate_modal(view)
      submit_generate(view, %{"name" => "Unbound Cert", "proxy_user_id" => ""})

      assert has_element?(view, "#generated-access-certificate-reveal")

      [stored] =
        ProxyClientCertificate
        |> Ash.Query.filter(name == "Unbound Cert")
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      assert stored.proxy_user_id == nil,
             "generating without a proxy user must be allowed — binding happens later"

      assert has_element?(view, "#access-certificate-unassigned-#{stored.id}")
    end

    test "invalid validity_days keeps the modal open with an error and creates nothing", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      cert_user =
        create_proxy_user(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      open_generate_modal(view)

      submit_generate(view, %{
        "name" => "Bad Validity Cert",
        "proxy_user_id" => cert_user.id,
        "validity_days" => "0"
      })

      # Modal stays open with the error rendered; no reveal.
      assert has_element?(view, "form#generate-access-certificate-form")
      assert has_element?(view, "#generate-access-certificate-form-error")
      refute has_element?(view, "#generated-access-certificate-reveal")

      # Nothing was created.
      assert [] =
               ProxyClientCertificate
               |> Ash.Query.filter(name == "Bad Validity Cert")
               |> Ash.read!(tenant: tenant.id, authorize?: false)
    end

    test "generate button is not rendered when the feature is not licensed", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      put_secure_ingress_feature(false)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      refute has_element?(view, "#generate-access-certificate")
    end
  end

  describe "row actions" do
    test "deactivate and activate flip the active badge and the stored flag", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      cert = register_cert(tenant, proxy_user, %{name: "Toggle Access Cert"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "#access-cert-active-badge-#{cert.id}", "Active")

      view
      |> element("#deactivate-access-certificate-#{cert.id}")
      |> render_click()

      assert has_element?(view, "#access-cert-active-badge-#{cert.id}", "Inactive")

      reloaded = Ash.get!(ProxyClientCertificate, cert.id, tenant: tenant.id, authorize?: false)
      assert reloaded.active == false

      view
      |> element("#activate-access-certificate-#{cert.id}")
      |> render_click()

      assert has_element?(view, "#access-cert-active-badge-#{cert.id}", "Active")

      reloaded = Ash.get!(ProxyClientCertificate, cert.id, tenant: tenant.id, authorize?: false)
      assert reloaded.active == true
    end

    test "delete removes the certificate from the list and the database", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      cert = register_cert(tenant, proxy_user, %{name: "Deletable Access Cert"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert render(view) =~ "Deletable Access Cert"

      view
      |> element("#delete-access-certificate-#{cert.id}")
      |> render_click()

      refute render(view) =~ "Deletable Access Cert"

      assert {:error, %Ash.Error.Invalid{}} =
               Ash.get(ProxyClientCertificate, cert.id, tenant: tenant.id, authorize?: false)
    end
  end

  describe "license gating (:secure_ingress)" do
    test "write controls are not rendered when the feature is not licensed", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      cert = register_cert(tenant, proxy_user, %{name: "Gated Access Cert"})
      put_secure_ingress_feature(false)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      # No write controls anywhere: no create button, no row mutations.
      refute has_element?(view, "#new-access-certificate")
      refute has_element?(view, "#delete-access-certificate-#{cert.id}")
      refute has_element?(view, "#deactivate-access-certificate-#{cert.id}")
      refute has_element?(view, "form#access-certificate-form")
    end
  end

  describe "pagination" do
    test "shows ten certificates and moves the eleventh to page 2", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      certs =
        for i <- 1..11 do
          register_cert(tenant, proxy_user, %{
            name: "Paged Access Cert #{i}",
            cert_pem: distinct_cert_pem()
          })
        end

      first = List.first(certs)
      eleventh = List.last(certs)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#access-certificates-list") == 10
      assert has_element?(view, "#access-cert-active-badge-#{first.id}")
      refute has_element?(view, "#access-cert-active-badge-#{eleventh.id}")
      assert has_element?(view, "[phx-click='certificates_page'][phx-value-page='2']")

      view
      |> element("[phx-click='certificates_page'][phx-value-page='2']")
      |> render_click()

      assert row_count(view, "#access-certificates-list") == 1
      assert has_element?(view, "#access-cert-active-badge-#{eleventh.id}")
      refute has_element?(view, "#access-cert-active-badge-#{first.id}")
    end

    test "renders no pagination control while every certificate fits on one page", %{
      conn: conn,
      admin: admin,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      for i <- 1..3 do
        register_cert(tenant, proxy_user, %{
          name: "Short List Cert #{i}",
          cert_pem: distinct_cert_pem()
        })
      end

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#access-certificates-list") == 3
      refute has_element?(view, "[phx-click='certificates_page']")
    end
  end

  # Fingerprint uniqueness on ProxyClientCertificate is global, so a list of
  # eleven rows means eleven distinct leaves — the shared fixture cert can
  # only ever be registered once.
  defp distinct_cert_pem, do: generated_cert_pem(90)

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
