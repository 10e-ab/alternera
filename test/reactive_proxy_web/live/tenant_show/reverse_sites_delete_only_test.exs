defmodule ReactiveProxyWeb.TenantShow.ReverseSitesDeleteOnlyTest do
  @moduledoc """
  Reverse sites and server certificates block deleting a tenant, and a move
  back to the free-tier default is never gated. So once licensing stops
  covering `:reverse_proxy`, the Reverse Sites tab stays for as long as the
  tenant holds either kind of row — in a delete-only mode: the lists and
  their delete buttons, a notice, and nothing that creates, edits or toggles.
  With no rows left the tab is hidden and its URL id lands on the default tab.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Proxy.ReverseSite
  alias ReactiveProxy.SSL.ServerCertificate

  setup_all do
    {:ok, suite: generate_cert_suite(hostnames: ["lapsed.acme.example"], days: 365)}
  end

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=reverse_sites"

  # Scoped to this test process and the LiveView it spawns.
  defp put_reverse_proxy_feature(enabled) do
    global = Application.get_env(:reactive_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :reverse_proxy, enabled))
  end

  # Created while licensed, the way a tenant whose licence later lapsed would
  # have created them.
  defp create_site(tenant, attrs \\ %{}) do
    defaults = %{
      name: "Site #{System.unique_integer([:positive])}",
      hostnames: ["site-#{System.unique_integer([:positive])}.rp-lapsed.example"],
      upstream_scheme: :http,
      upstream_host: "10.0.0.12",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_cert(tenant, suite, attrs \\ %{}) do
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

  # Same generator as server_certificates_tab_test.exs. The window opens
  # YESTERDAY: `pkix_test_data` stamps a bare date at 13:00 UTC, so "today"
  # is not yet valid before then and the create action refuses it.
  defp generate_cert_suite(opts) do
    today = Date.utc_today()
    days = Keyword.fetch!(opts, :days)
    validity = {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, days))}

    san =
      opts
      |> Keyword.fetch!(:hostnames)
      |> Enum.map(fn hostname -> {:dNSName, String.to_charlist(hostname)} end)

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

  defp site_exists?(site, tenant) do
    match?(
      {:ok, %ReverseSite{}},
      Ash.get(ReverseSite, site.id, tenant: tenant.id, authorize?: false, not_found_error?: false)
    )
  end

  defp cert_exists?(cert, tenant) do
    match?(
      {:ok, %ServerCertificate{}},
      Ash.get(ServerCertificate, cert.id,
        tenant: tenant.id,
        authorize?: false,
        not_found_error?: false
      )
    )
  end

  defp site_count(tenant) do
    ReverseSite |> Ash.read!(tenant: tenant.id, authorize?: false) |> length()
  end

  describe "unlicensed with rows left" do
    test "the tab stays, delete-only", %{conn: conn, tenant: tenant, suite: suite} do
      site = create_site(tenant, %{name: "Lapsed Site"})
      cert = create_cert(tenant, suite, %{name: "Lapsed Cert"})
      put_reverse_proxy_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert has_element?(view, "button[data-tab-item]", "Reverse Sites")
      assert has_element?(view, "#reverse-sites-delete-only-notice")
      assert has_element?(view, "#reverse-sites-list", "Lapsed Site")
      assert has_element?(view, "#server-certificates-list", "Lapsed Cert")

      # Everything that creates, edits or toggles is gone...
      refute has_element?(view, "#toggle-reverse-proxy")
      refute has_element?(view, "#new-reverse-site")
      refute has_element?(view, "#toggle-site-#{site.id}")
      refute has_element?(view, "#edit-site-#{site.id}")
      refute has_element?(view, "#reverse-site-form")
      refute has_element?(view, "#new-server-certificate")
      refute has_element?(view, "#generate-server-certificate")
      refute has_element?(view, "#server-certificate-form")
      refute has_element?(view, "#generate-certificate-form")

      # ...and the deletes stay.
      assert has_element?(view, "#delete-site-#{site.id}")
      assert has_element?(view, "#delete-certificate-#{cert.id}")
    end

    test "hand-sent site writes are refused", %{conn: conn, tenant: tenant} do
      site = create_site(tenant, %{name: "Untouched", enabled: true})
      put_reverse_proxy_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      component = with_target(view, "#reverse-sites-tab")

      render_click(component, "show_create_site_modal", %{})
      render_click(component, "edit_site", %{"id" => site.id})
      refute has_element?(view, "#reverse-site-form")

      render_click(component, "toggle_site", %{"id" => site.id})
      render_click(component, "toggle_reverse_proxy", %{})

      render_submit(component, "save_site", %{
        "site_form" => %{
          "name" => "Sneaked In",
          "hostnames" => "sneaked.rp-lapsed.example",
          "upstream_scheme" => "http",
          "upstream_host" => "upstream.internal",
          "upstream_port" => "8080",
          "host_header_policy" => "preserve",
          "forward_headers" => "true",
          "enabled" => "true",
          "server_certificate_id" => ""
        }
      })

      assert site_count(tenant) == 1
      reloaded = Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
      assert reloaded.enabled
      assert reloaded.name == "Untouched"

      refute Ash.get!(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false).reverse_proxy_enabled
    end

    test "hand-sent certificate writes are refused", %{conn: conn, tenant: tenant, suite: suite} do
      cert = create_cert(tenant, suite)
      put_reverse_proxy_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      component = with_target(view, "#server-certificates-tab")

      render_click(component, "show_upload_certificate_modal", %{})
      render_click(component, "show_generate_certificate_modal", %{})
      refute has_element?(view, "#server-certificate-form")
      refute has_element?(view, "#generate-certificate-form")

      render_submit(component, "save_certificate", %{
        "certificate_form" => %{
          "name" => "Sneaked In",
          "cert_pem" => suite.cert_pem,
          "chain_pem" => suite.chain_pem,
          "key_pem" => suite.key_pem
        }
      })

      render_submit(component, "generate_certificate", %{
        "generate_form" => %{
          "name" => "Minted",
          "subjects" => "minted.rp-lapsed.example",
          "validity_days" => "30"
        }
      })

      assert [%{id: id}] = Ash.read!(ServerCertificate, tenant: tenant.id, authorize?: false)
      assert id == cert.id
    end

    test "a site can be deleted, and the tab stays while another row is left", %{
      conn: conn,
      tenant: tenant
    } do
      doomed = create_site(tenant, %{name: "Doomed"})
      kept = create_site(tenant, %{name: "Kept"})
      put_reverse_proxy_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      view |> element("#delete-site-#{doomed.id}") |> render_click()

      refute site_exists?(doomed, tenant)
      assert site_exists?(kept, tenant)
      refute has_element?(view, "#delete-site-#{doomed.id}")
      assert has_element?(view, "#delete-site-#{kept.id}")
      assert has_element?(view, "button[data-tab-item]", "Reverse Sites")
    end

    test "a certificate still used by a site is refused until the site is gone", %{
      conn: conn,
      tenant: tenant,
      suite: suite
    } do
      cert = create_cert(tenant, suite)
      site = create_site(tenant, %{server_certificate_id: cert.id})
      put_reverse_proxy_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      view |> element("#delete-certificate-#{cert.id}") |> render_click()
      assert cert_exists?(cert, tenant)
      assert has_element?(view, "#server-certificates-error")

      view |> element("#delete-site-#{site.id}") |> render_click()
      refute site_exists?(site, tenant)

      view |> element("#delete-certificate-#{cert.id}") |> render_click()
      refute cert_exists?(cert, tenant)
    end

    test "deleting the last row hides the tab and moves to the default tab", %{
      conn: conn,
      tenant: tenant,
      suite: suite
    } do
      cert = create_cert(tenant, suite)
      put_reverse_proxy_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      assert has_element?(view, "button[data-tab-item]", "Reverse Sites")

      view |> element("#delete-certificate-#{cert.id}") |> render_click()

      refute cert_exists?(cert, tenant)
      path = assert_patch(view)
      assert path =~ "tenants_tab=settings"
      refute has_element?(view, "button[data-tab-item]", "Reverse Sites")
      assert has_element?(view, "#settings-tab")
    end
  end

  describe "unlicensed with no rows" do
    test "the tab is hidden and its URL id lands on the default tab", %{
      conn: conn,
      tenant: tenant
    } do
      put_reverse_proxy_feature(false)

      assert {:error, {:live_redirect, %{to: to}}} = live(conn, tab_path(tenant))
      assert to =~ "tenants_tab=settings"

      {:ok, view, _html} = live(conn, to)
      refute has_element?(view, "button[data-tab-item]", "Reverse Sites")
      refute has_element?(view, "#reverse-sites-delete-only-notice")
      assert has_element?(view, "#settings-tab")
    end
  end

  describe "licensed" do
    test "the tab is unchanged", %{conn: conn, tenant: tenant, suite: suite} do
      site = create_site(tenant)
      create_cert(tenant, suite)
      put_reverse_proxy_feature(true)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      refute has_element?(view, "#reverse-sites-delete-only-notice")
      assert has_element?(view, "#toggle-reverse-proxy")
      assert has_element?(view, "#new-reverse-site")
      assert has_element?(view, "#toggle-site-#{site.id}")
      assert has_element?(view, "#edit-site-#{site.id}")
      assert has_element?(view, "#delete-site-#{site.id}")
      assert has_element?(view, "#new-server-certificate")
      assert has_element?(view, "#generate-server-certificate")
    end
  end
end
