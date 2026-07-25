defmodule ReactiveProxyWeb.ReverseSitesTabTest do
  @moduledoc """
  Tests for the Reverse Sites tab in tenant show (026-reverse-proxy-support,
  T030): rendering, license gating (visible but locked, FR-030), site create
  happy path, and backend error surfacing (hostname conflict, site limit).

  Follows the AuthorizationTab test conventions: full-page mounts via
  `/tenants/:id?tenants_tab=reverse_sites` with a tenant-admin actor.
  """

  # async: false — the license-gating test mutates the global :features
  # application env (same pattern as reverse_sites_api_test.exs).
  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.ReverseSite

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "reverse-sites-admin-#{unique_id}@test.com",
        name: "Reverse Sites Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=reverse_sites"

  defp create_site(tenant, attrs) do
    defaults = %{
      name: "Site #{System.unique_integer([:positive])}",
      hostnames: ["site-#{System.unique_integer([:positive])}.rp-test.example"],
      upstream_scheme: :http,
      upstream_host: "10.0.0.12",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp put_reverse_proxy_feature(enabled) do
    original = Application.get_env(:reactive_proxy, :features)

    Application.put_env(
      :reactive_proxy,
      :features,
      Map.put(original || %{}, :reverse_proxy, enabled)
    )

    on_exit(fn ->
      case original do
        nil -> Application.delete_env(:reactive_proxy, :features)
        value -> Application.put_env(:reactive_proxy, :features, value)
      end
    end)
  end

  defp submit_site_form(view, overrides) do
    params =
      Map.merge(
        %{
          "name" => "Created Site",
          "hostnames" => "created.rp-test.example",
          "upstream_scheme" => "http",
          "upstream_host" => "upstream.internal",
          "upstream_port" => "8080",
          "host_header_policy" => "preserve",
          "forward_headers" => "true",
          "enabled" => "true",
          "server_certificate_id" => ""
        },
        overrides
      )

    view
    |> form("form#reverse-site-form", %{"site_form" => params})
    |> render_submit()
  end

  describe "rendering" do
    test "lists sites with hostnames, upstream, enabled badge and master switch", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      site =
        create_site(tenant, %{
          name: "Docs Site",
          hostnames: ["docs.rp-test.example"],
          upstream_scheme: :https,
          upstream_port: 8443
        })

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      html = render(view)

      assert html =~ "Docs Site"
      assert html =~ "docs.rp-test.example"
      assert html =~ "https://10.0.0.12:8443"
      assert has_element?(view, "#toggle-site-#{site.id}")

      # Master switch + usage counter (site count of max_reverse_sites).
      assert has_element?(view, "#toggle-reverse-proxy")
      assert has_element?(view, "#reverse-sites-usage", "1 of #{tenant.max_reverse_sites}")

      # The license notice is absent when licensed.
      refute has_element?(view, "#reverse-proxy-license-notice")
    end

    test "master switch enables reverse proxy for the tenant", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      refute tenant.reverse_proxy_enabled

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#toggle-reverse-proxy")
      |> render_click()

      updated = Ash.get!(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
      assert updated.reverse_proxy_enabled

      html = render(view)
      assert html =~ "Disable Reverse Proxy"
    end

    test "enable/disable toggles a site", %{conn: conn, admin: admin, tenant: tenant} do
      site = create_site(tenant, %{name: "Toggleable", enabled: false})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#toggle-site-#{site.id}")
      |> render_click()

      updated = Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
      assert updated.enabled
    end
  end

  describe "license gating (FR-030)" do
    test "tab is visible but locked when :reverse_proxy is not licensed", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # Create while licensed (the resource's FeatureLicensed validation runs
      # even with authorize?: false), then flip the license off for the mount.
      site = create_site(tenant, %{name: "Existing Site"})
      put_reverse_proxy_feature(false)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      # The tab still renders its content...
      assert has_element?(view, "button[data-tab-item]", "Reverse Sites")
      assert render(view) =~ "Existing Site"

      # ...but shows the license notice and disables all write controls.
      assert has_element?(view, "#reverse-proxy-license-notice")
      assert render(view) =~ "requires a license"
      assert has_element?(view, "#new-reverse-site[disabled]")
      assert has_element?(view, "#toggle-site-#{site.id}[disabled]")
      assert has_element?(view, "#edit-site-#{site.id}[disabled]")
      assert has_element?(view, "#delete-site-#{site.id}[disabled]")

      # Turning the master switch ON is also locked while unlicensed.
      assert has_element?(view, "#toggle-reverse-proxy[disabled]")
    end
  end

  describe "site create" do
    test "admin creates a site", %{conn: conn, admin: admin, tenant: tenant} do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-reverse-site")
      |> render_click()

      html =
        submit_site_form(view, %{
          "name" => "Created Site",
          "hostnames" => "created.rp-test.example",
          "host_header_policy" => "rewrite"
        })

      assert html =~ "Created Site"
      assert html =~ "created.rp-test.example"

      # Modal closed after a successful create.
      refute has_element?(view, "form#reverse-site-form")

      # Persisted with the parsed hostname list.
      {:ok, [site]} =
        Ash.read(ReverseSite |> Ash.Query.load(:hostnames),
          tenant: tenant.id,
          authorize?: false
        )

      assert site.name == "Created Site"
      assert site.hostnames == ["created.rp-test.example"]
      assert site.host_header_policy == :rewrite
    end
  end

  describe "error surfacing" do
    test "hostname conflict surfaces the taken-hostname error", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      create_site(tenant, %{hostnames: ["dupe.rp-test.example"]})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-reverse-site")
      |> render_click()

      html =
        submit_site_form(view, %{
          "name" => "Second Site",
          "hostnames" => "dupe.rp-test.example"
        })

      assert html =~ "dupe.rp-test.example"
      assert html =~ "already in use"
      # Modal stays open with the form still present since creation failed.
      assert has_element?(view, "form#reverse-site-form")
    end

    test "site limit reached surfaces the configured limit", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      tenant
      |> Ash.Changeset.for_update(:update_reverse_proxy, %{max_reverse_sites: 1})
      |> Ash.update!(authorize?: false)

      create_site(tenant, %{})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-reverse-site")
      |> render_click()

      html =
        submit_site_form(view, %{
          "name" => "One Too Many",
          "hostnames" => "over-limit.rp-test.example"
        })

      assert html =~ "limit reached"
      assert html =~ "max_reverse_sites: 1"
      assert has_element?(view, "form#reverse-site-form")
    end

    test "invalid hostname surfaces the syntax error", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-reverse-site")
      |> render_click()

      html =
        submit_site_form(view, %{
          "name" => "Bad Hostname Site",
          "hostnames" => "api.*.acme.example"
        })

      assert html =~ "invalid hostname"
      assert has_element?(view, "form#reverse-site-form")
    end
  end
end
