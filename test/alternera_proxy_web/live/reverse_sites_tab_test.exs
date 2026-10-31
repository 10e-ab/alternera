defmodule AlterneraProxyWeb.ReverseSitesTabTest do
  @moduledoc """
  Tests for the Reverse Sites tab in tenant show (026-reverse-proxy-support,
  T030): rendering, license gating (tab hidden on the free tier unless rows
  are left to delete, FR-030), site
  create happy path, and backend error surfacing (hostname conflict, site
  limit).

  Follows the AuthorizationTab test conventions: full-page mounts via
  `/tenants/:id?tenants_tab=reverse_sites` with a tenant-admin actor.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.ReverseSite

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
      hostnames: ["site-#{System.unique_integer([:positive])}.alternera-test.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Scoped to this test process (and the LiveView it spawns) rather than the
  # global app env, so the module can stay async. Dies with the test process.
  defp put_reverse_proxy_feature(enabled) do
    global = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(global, :reverse_proxy, enabled)
    )
  end

  defp submit_site_form(view, overrides) do
    params =
      Map.merge(
        %{
          "name" => "Created Site",
          "hostnames" => "created.alternera-test.example",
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
          hostnames: ["docs.alternera-test.example"],
          upstream_scheme: :https,
          upstream_port: 8443
        })

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      html = render(view)

      assert html =~ "Docs Site"
      assert html =~ "docs.alternera-test.example"
      assert html =~ "https://origin.example:8443"
      assert has_element?(view, "#toggle-site-#{site.id}")

      # Master switch + usage counter (site count of max_reverse_sites).
      assert has_element?(view, "#toggle-reverse-proxy")
      assert has_element?(view, "#reverse-sites-usage", "1 of #{tenant.max_reverse_sites}")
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

      updated = Ash.get!(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)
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
    test "tab is hidden when :reverse_proxy is not licensed", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      put_reverse_proxy_feature(false)

      conn = log_in_user(conn, admin)

      # The direct tab URL lands on the default tab...
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, tab_path(tenant))
      {:ok, view, _html} = live(conn, to)

      # ...where the tab button is gone from the tab bar and no reverse-site
      # control renders.
      refute has_element?(view, "button[data-tab-item]", "Reverse Sites")
      refute has_element?(view, "#new-reverse-site")
      refute has_element?(view, "#toggle-reverse-proxy")
    end
  end

  describe "the New Reverse Site form" do
    test "the Hostnames placeholder breaks its lines",
         %{conn: conn, tenant: tenant, admin: admin} do
      put_reverse_proxy_feature(true)
      {:ok, view, _html} = conn |> log_in_user(admin) |> live(tab_path(tenant))
      view |> element("#new-reverse-site") |> render_click()

      placeholder =
        view
        |> element("textarea[name='site_form[hostnames]']")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("placeholder")

      assert placeholder == ["api.example.com\n*.example.com"]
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
          "hostnames" => "created.alternera-test.example",
          "host_header_policy" => "rewrite"
        })

      assert html =~ "Created Site"
      assert html =~ "created.alternera-test.example"

      # Modal closed after a successful create.
      refute has_element?(view, "form#reverse-site-form")

      # Persisted with the parsed hostname list.
      {:ok, [site]} =
        Ash.read(ReverseSite |> Ash.Query.load(:hostnames),
          tenant: tenant.id,
          authorize?: false
        )

      assert site.name == "Created Site"
      assert site.hostnames == ["created.alternera-test.example"]
      assert site.host_header_policy == :rewrite
    end
  end

  describe "an answer-only site (no upstream)" do
    test "the list says the site has no upstream", %{conn: conn, admin: admin, tenant: tenant} do
      create_site(tenant, %{
        name: "Answer Only",
        upstream_scheme: nil,
        upstream_host: nil,
        upstream_port: nil
      })

      {:ok, view, _html} = live(log_in_user(conn, admin), tab_path(tenant))

      assert render(view) =~ "No upstream (pipelines answer)"
    end

    test "checking No upstream hides the upstream fields and creates the site without one", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      {:ok, view, _html} = live(log_in_user(conn, admin), tab_path(tenant))

      view |> element("#new-reverse-site") |> render_click()
      assert has_element?(view, "#reverse-site-upstream-fields")

      view
      |> form("form#reverse-site-form", %{
        "site_form" => %{"name" => "API platform", "answer_only" => "true"}
      })
      |> render_change()

      refute has_element?(view, "#reverse-site-upstream-fields")
      assert has_element?(view, "#reverse-site-answer-only[checked]")

      view
      |> form("form#reverse-site-form", %{
        "site_form" => %{"hostnames" => "api-platform.alternera-test.example"}
      })
      |> render_submit()

      refute has_element?(view, "form#reverse-site-form")

      {:ok, [site]} = Ash.read(ReverseSite, tenant: tenant.id, authorize?: false)
      assert {site.upstream_scheme, site.upstream_host, site.upstream_port} == {nil, nil, nil}
    end

    test "an edit removes a site's upstream and opens with the box checked", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      site = create_site(tenant, %{name: "Fronting"})
      {:ok, view, _html} = live(log_in_user(conn, admin), tab_path(tenant))

      view |> element("#edit-site-#{site.id}") |> render_click()
      refute has_element?(view, "#reverse-site-answer-only[checked]")

      view
      |> form("form#reverse-site-form", %{"site_form" => %{"answer_only" => "true"}})
      |> render_change()

      view |> form("form#reverse-site-form") |> render_submit()

      updated = Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
      assert updated.upstream_host == nil
      assert updated.name == "Fronting"

      view |> element("#edit-site-#{site.id}") |> render_click()
      assert has_element?(view, "#reverse-site-answer-only[checked]")
      refute has_element?(view, "#reverse-site-upstream-fields")
    end
  end

  describe "error surfacing" do
    test "hostname conflict surfaces the taken-hostname error", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      create_site(tenant, %{hostnames: ["dupe.alternera-test.example"]})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element("#new-reverse-site")
      |> render_click()

      html =
        submit_site_form(view, %{
          "name" => "Second Site",
          "hostnames" => "dupe.alternera-test.example"
        })

      assert html =~ "dupe.alternera-test.example"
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
          "hostnames" => "over-limit.alternera-test.example"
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

    test "a one-label wildcard says why it is refused", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))
      view |> element("#new-reverse-site") |> render_click()

      html = submit_site_form(view, %{"name" => "Broad", "hostnames" => "*.com"})

      assert html =~ "a wildcard needs at least two labels after"
      assert has_element?(view, "form#reverse-site-form")
    end

    test "over 50 hostnames names the limit", %{conn: conn, admin: admin, tenant: tenant} do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))
      view |> element("#new-reverse-site") |> render_click()

      tag = System.unique_integer([:positive])
      hostnames = Enum.map_join(1..51, "\n", &"h#{&1}-#{tag}.alternera-test.example")

      html = submit_site_form(view, %{"name" => "Many", "hostnames" => hostnames})

      assert html =~ "a site can have at most 50 hostnames"
    end
  end

  describe "pagination" do
    test "shows ten sites and moves the eleventh to page 2", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      raise_site_limit!(tenant, 50)

      sites = for i <- 1..11, do: create_site(tenant, %{name: "Paged Site #{i}"})

      first = List.first(sites)
      eleventh = List.last(sites)

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#reverse-sites-list") == 10
      assert has_element?(view, "#toggle-site-#{first.id}")
      refute has_element?(view, "#toggle-site-#{eleventh.id}")
      assert has_element?(view, "[phx-click='sites_page'][phx-value-page='2']")

      view
      |> element("[phx-click='sites_page'][phx-value-page='2']")
      |> render_click()

      assert row_count(view, "#reverse-sites-list") == 1
      assert has_element?(view, "#toggle-site-#{eleventh.id}")
      refute has_element?(view, "#toggle-site-#{first.id}")
    end

    test "renders no pagination control while every site fits on one page", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      for i <- 1..3, do: create_site(tenant, %{name: "Short List Site #{i}"})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert row_count(view, "#reverse-sites-list") == 3
      refute has_element?(view, "[phx-click='sites_page']")
    end
  end

  # `max_reverse_sites` defaults to 10, and `EnforceSiteLimit` refuses the
  # eleventh create — a second page needs the limit lifted first.
  defp raise_site_limit!(tenant, limit) do
    tenant
    |> Ash.Changeset.for_update(:update_reverse_proxy, %{max_reverse_sites: limit})
    |> Ash.update!(authorize?: false)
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
