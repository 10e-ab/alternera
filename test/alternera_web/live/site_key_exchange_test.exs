defmodule AlterneraWeb.SiteKeyExchangeTest do
  @moduledoc """
  A reverse site's own client key exchange setting where it is edited and
  shown: the Workbench site editor's choice, its "What applies" list and
  its summary, the plain-HTTP site's disabled choice, the Sites list's
  column and the Key exchange page's list of sites with a setting of their
  own.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Accounts.Tenant
  alias Alternera.Proxy.ReverseSite
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.Settings
  alias AlterneraWeb.TenantShow.SiteKeyExchange
  alias AlterneraWeb.Workbench.ReverseSiteItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()

    admin =
      create_user(%{
        email: "site-kx-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    {certificate, _fixture} = ReverseProxyTestHelpers.create_server_certificate!(tenant)
    host = "cards-#{System.unique_integer([:positive])}.alternera-test.example"

    site =
      create_site(tenant, %{
        name: "Card API",
        hostnames: [host],
        server_certificate_id: certificate.id
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, site: site, host: host}
  end

  defp create_site(tenant, attrs) do
    defaults = %{
      name: "Site #{System.unique_integer([:positive])}",
      hostnames: ["site-#{System.unique_integer([:positive])}.alternera-test.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp set_tenant(tenant, attrs) do
    {:ok, tenant} = Tenant.update(tenant, attrs, authorize?: false)
    Settings.update_tenant_settings(tenant.id, tenant)
    tenant
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp change(view, params) do
    view
    |> form("#p0-reverse-site-form", %{"site_form" => params})
    |> render_change()
  end

  defp reload(site, tenant),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  test "a site follows the tenant until it chooses, and saves Require in report-only first",
       %{conn: conn, tenant: tenant, site: site, host: host} do
    set_tenant(tenant, %{key_exchange_client: :require})
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    assert has_element?(view, "#p0-reverse-site-key-exchange-tenant[checked]")

    assert has_element?(
             view,
             "#p0-reverse-site-key-exchange",
             "(Require post-quantum, report only)"
           )

    assert has_element?(view, "#p0-reverse-site-key-exchange-applies", host)
    assert has_element?(view, "#p0-reverse-site-key-exchange-applies", "the tenant's setting")

    change(view, %{"key_exchange_client" => "prefer"})
    assert has_element?(view, "#p0-reverse-site-key-exchange-applies", "this site")
    assert has_element?(view, "#p0-reverse-site-key-exchange-applies", "Prefer")
    view |> element("#wb-reverse-site-save") |> render_click()
    assert reload(site, tenant).key_exchange_client == :prefer

    change(view, %{"key_exchange_client" => "require"})
    assert has_element?(view, "#p0-reverse-site-key-exchange-report-only[checked]")
    view |> element("#wb-reverse-site-save") |> render_click()
    saved = reload(site, tenant)
    assert saved.key_exchange_client == :require
    assert saved.key_exchange_client_report_only

    change(view, %{"key_exchange_client_report_only" => "false"})
    view |> element("#wb-reverse-site-save") |> render_click()
    refute reload(site, tenant).key_exchange_client_report_only

    change(view, %{"key_exchange_client" => "tenant"})
    view |> element("#wb-reverse-site-save") |> render_click()
    assert reload(site, tenant).key_exchange_client == nil
  end

  test "a host exception that wins over the site is named in What applies",
       %{conn: conn, tenant: tenant, site: site} do
    set_tenant(tenant, %{
      key_exchange_exceptions: [
        %{
          "pattern" => "*.alternera-test.example",
          "direction" => "client",
          "setting" => "require",
          "reason" => "Card data"
        }
      ]
    })

    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))
    change(view, %{"key_exchange_client" => "prefer"})

    assert has_element?(view, "#p0-reverse-site-key-exchange-applies", "Require, enforced")
    assert has_element?(view, "#p0-reverse-site-key-exchange-applies", "*.alternera-test.example")
  end

  test "a wildcard hostname lists the exceptions for names below it" do
    exception = fn pattern, setting ->
      %{"pattern" => pattern, "direction" => "client", "setting" => setting, "reason" => "Old"}
    end

    settings = %{
      key_exchange_client: :prefer,
      key_exchange_client_report_only: true,
      key_exchange_exceptions: [
        exception.("legacy.example.com", "classical_only"),
        exception.("*.old.example.com", "allow_classical"),
        exception.("api.example.com", "allow_classical"),
        exception.("other.example.org", "classical_only"),
        %{exception.("up.example.com", "require") | "direction" => "upstream"}
      ]
    }

    site = %{key_exchange_client: :require, key_exchange_client_report_only: false}

    assert SiteKeyExchange.applies(settings, site, ["*.example.com", "api.example.com"]) == [
             {"*.example.com", :require, :site},
             {"*.old.example.com", :prefer, {:exception, "*.old.example.com"}},
             {"legacy.example.com", :classical_only, {:exception, "legacy.example.com"}},
             {"api.example.com", :prefer, {:exception, "api.example.com"}}
           ]
  end

  test "the editor counts the site's recent client connections",
       %{conn: conn, tenant: tenant, site: site, host: host} do
    for {group, marked} <- [{"X25519MLKEM768", nil}, {"x25519", true}, {"x25519", true}] do
      create_inbound_connection(tenant, %{
        sni_hostname: host,
        auth_method: "reverse_site",
        client_ip: "198.51.100.7",
        tls_version: "TLS 1.3",
        key_exchange: group,
        key_exchange_would_refuse: marked
      })
    end

    # Another site's host is not counted.
    create_inbound_connection(tenant, %{
      sni_hostname: "other.example",
      tls_version: "TLS 1.3",
      key_exchange: "x25519"
    })

    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    assert has_element?(
             view,
             "#p0-reverse-site-key-exchange-summary",
             "3 client connections, 33% post-quantum."
           )

    assert has_element?(
             view,
             "#p0-reverse-site-key-exchange-summary",
             "2 would be refused, from 1 client."
           )
  end

  test "a plain-HTTP site shows the choice disabled and keeps its value on save",
       %{conn: conn, tenant: tenant} do
    site = create_site(tenant, %{name: "Status", key_exchange_client: :prefer})
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    assert has_element?(view, "#p0-reverse-site-key-exchange[disabled]")
    assert has_element?(view, "#p0-reverse-site-key-exchange", "Needs a server certificate")
    refute has_element?(view, "#p0-reverse-site-key-exchange-applies")

    change(view, %{"upstream_port" => "9091"})
    view |> element("#wb-reverse-site-save") |> render_click()
    assert reload(site, tenant).key_exchange_client == :prefer
  end

  test "the Sites list and the Key exchange page show a site's own setting",
       %{conn: conn, tenant: tenant, site: site} do
    {:ok, _} =
      site
      |> Ash.Changeset.for_update(:update, %{key_exchange_client: :require})
      |> Ash.update(authorize?: false, tenant: tenant.id)

    other = create_site(tenant, %{name: "Plain"})

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")
    html = render(view)
    assert html =~ "Require, report only"
    assert html =~ "Plain HTTP"

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=key_exchange")
    render_async(view)
    assert has_element?(view, "#key-exchange-own-site-#{site.id}", "Card API")
    assert has_element?(view, "#key-exchange-own-site-#{site.id}", "Require, report only")
    refute has_element?(view, "#key-exchange-own-site-#{other.id}")
  end
end
