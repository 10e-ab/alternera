defmodule AlterneraWeb.WorkbenchReverseSiteItemTest do
  @moduledoc """
  A reverse site's editor as a Workbench tab (`Workbench.ReverseSiteItem`):
  it edits and saves the site, creates one from `reverse-site:<tenant>:new`
  and takes the saved site's key, asks before closing over unsaved changes,
  switches serving at once and deletes the site. The Sites page's
  New and Edit open it.

  As in `workbench_client_item_test.exs`, the hook's events are pushed
  with `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias Alternera.Proxy.ReverseSite
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReverseSiteItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()

    admin =
      create_user(%{
        email: "wb-reverse-site-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    site = create_site(tenant, %{name: "Public API"})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, site: site}
  end

  defp create_site(tenant, attrs) do
    defaults = %{
      name: "Site #{System.unique_integer([:positive])}",
      hostnames: [hostname()],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp hostname, do: "site-#{System.unique_integer([:positive])}.alternera-test.example"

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
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false, load: [:hostnames])

  test "creates a site in the page's tenant when it is not the user's default", ctx do
    other = create_tenant()
    admin = create_user(%{current_tenant_id: ctx.tenant.id})
    create_membership(admin, other, "tenant_admin")

    {:ok, view, _html} =
      ctx.conn |> log_in_user(admin) |> live_isolated(WorkbenchLive, session: %{})

    page = "http://localhost/tenants/#{other.id}?tenant_id=#{other.id}"
    render_hook(view, "init", %{"url" => page, "stored" => nil})
    render_hook(view, "open", %{"item" => "reverse-site:#{other.id}:new"})

    change(view, %{
      "name" => "Elsewhere",
      "hostnames" => hostname(),
      "upstream_scheme" => "http",
      "upstream_host" => "origin.example",
      "upstream_port" => "8080"
    })

    view |> element("#wb-reverse-site-save") |> render_click()

    assert [%{name: "Elsewhere"}] = Ash.read!(ReverseSite, tenant: other.id, authorize?: false)
  end

  test "edits a site and saves it", %{conn: conn, tenant: tenant, site: site} do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    assert has_element?(view, "#workbench-tab-0-select", "Public API")
    refute has_element?(view, "#wb-reverse-site-discard:not([disabled])")

    change(view, %{"upstream_port" => "9090", "send_server_timing" => "true"})
    assert has_element?(view, "#wb-reverse-site-discard:not([disabled])")

    view |> element("#wb-reverse-site-save") |> render_click()

    saved = reload(site, tenant)
    assert saved.upstream_port == 9090
    assert saved.send_server_timing
    refute has_element?(view, "#wb-reverse-site-discard:not([disabled])")
  end

  test "sets the site's upstream connections, and an empty box goes back to the default", %{
    conn: conn,
    tenant: tenant,
    site: site
  } do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))
    assert has_element?(view, "input[name='site_form[upstream_pool_size]'][placeholder='64']")

    change(view, %{"upstream_pool_size" => "200"})
    view |> element("#wb-reverse-site-save") |> render_click()
    assert reload(site, tenant).upstream_pool_size == 200

    change(view, %{"upstream_pool_size" => ""})
    view |> element("#wb-reverse-site-save") |> render_click()
    assert reload(site, tenant).upstream_pool_size == nil
  end

  test "sets the site's upstream HTTP/2 connections", %{conn: conn, tenant: tenant, site: site} do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    change(view, %{"upstream_http2_connections" => "5"})
    view |> element("#wb-reverse-site-save") |> render_click()
    assert reload(site, tenant).upstream_http2_connections == 5
  end

  test "unticking a box is a change that saves", %{conn: conn, tenant: tenant, site: site} do
    assert site.forward_headers
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    # An unticked box posts only its hidden "false".
    change(view, %{"forward_headers" => "false"})
    view |> element("#wb-reverse-site-save") |> render_click()

    refute reload(site, tenant).forward_headers
  end

  test "the section list jumps to each section, Delete in red", %{
    conn: conn,
    tenant: tenant,
    site: site
  } do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))
    html = render(view)

    for id <- ~w(hostnames upstream tls headers delete) do
      assert html =~ ~s(id="p0-reverse-site-#{id}"), "no section #{id}"

      assert has_element?(
               view,
               ~s(#p0-reverse-site-nav-#{id}[phx-click*="alternera:scroll-into-view"][phx-click*="#p0-reverse-site-#{id}"])
             )
    end

    assert has_element?(view, "#p0-reverse-site-nav-delete.text-red-700")
  end

  test "Discard puts the form back", %{conn: conn, tenant: tenant, site: site} do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    change(view, %{"name" => "Renamed"})
    view |> element("#wb-reverse-site-discard") |> render_click()

    refute has_element?(view, "#wb-reverse-site-discard:not([disabled])")
    assert has_element?(view, ~s(#p0-reverse-site-name[value="Public API"]))
    assert reload(site, tenant).name == "Public API"
  end

  test "creates a site and takes its key", %{conn: conn, tenant: tenant} do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, :new))

    assert has_element?(view, "#workbench-tab-0-select", "New reverse site")
    refute has_element?(view, "#p0-reverse-site-delete")

    host = hostname()

    change(view, %{
      "name" => "Shop",
      "hostnames" => host,
      "upstream_host" => "shop.internal",
      "upstream_port" => "8443"
    })

    view |> element("#wb-reverse-site-save") |> render_click()

    [created] =
      ReverseSite
      |> Ash.Query.filter(name == "Shop")
      |> Ash.Query.load(:hostnames)
      |> Ash.read!(authorize?: false, tenant: tenant.id)

    assert created.hostnames == [host]
    assert created.enabled
    assert has_element?(view, "#workbench-tab-0-select", "Shop")

    assert has_element?(
             view,
             "#" <> Workbench.item_dom_id(ReverseSiteItem.key(tenant.id, created.id))
           )
  end

  test "Save with no hostname is refused", %{conn: conn, tenant: tenant} do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, :new))

    change(view, %{"name" => "Nameless"})
    view |> element("#wb-reverse-site-save") |> render_click()

    assert has_element?(view, "#p0-reverse-site-error", "At least one hostname is required")
    assert has_element?(view, "#workbench-tab-0-select", "New reverse site")
  end

  test "No upstream hides the upstream and clears it on Save", %{
    conn: conn,
    tenant: tenant,
    site: site
  } do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))
    assert has_element?(view, "#p0-reverse-site-upstream-fields")

    change(view, %{"answer_only" => "true"})
    refute has_element?(view, "#p0-reverse-site-upstream-fields")

    view |> element("#wb-reverse-site-save") |> render_click()
    assert is_nil(reload(site, tenant).upstream_host)
  end

  test "Close asks first over unsaved changes", %{conn: conn, tenant: tenant, site: site} do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    change(view, %{"name" => "Renamed"})

    view |> element("#workbench-close") |> render_click()
    assert has_element?(view, "#wb-reverse-site-close-question")

    view |> element("#wb-reverse-site-keep-editing") |> render_click()
    refute has_element?(view, "#wb-reverse-site-close-question")

    view |> element("#workbench-close") |> render_click()
    view |> element("#wb-reverse-site-discard-close") |> render_click()

    refute has_element?(view, "#workbench-tab-0-select")
    assert reload(site, tenant).name == "Public API"
  end

  test "the serving switch acts at once and keeps other edits", %{
    conn: conn,
    tenant: tenant,
    site: site
  } do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    change(view, %{"name" => "Renamed"})
    view |> element("#p0-reverse-site-enabled") |> render_click()

    refute reload(site, tenant).enabled
    assert has_element?(view, "#p0-reverse-site-enabled-label", "Not served")
    # The rename is still unsaved; saving it does not serve the site again.
    assert has_element?(view, "#wb-reverse-site-discard:not([disabled])")

    view |> element("#wb-reverse-site-save") |> render_click()
    saved = reload(site, tenant)
    assert saved.name == "Renamed"
    refute saved.enabled
  end

  test "the serving switch does what it shows, though the site changed elsewhere", %{
    conn: conn,
    tenant: tenant,
    site: site
  } do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))
    assert has_element?(view, "#p0-reverse-site-enabled-label", "Served")

    # Another tab stops serving it; this editor still shows "Served".
    site
    |> Ash.Changeset.for_update(:disable, %{}, tenant: tenant.id)
    |> Ash.update!(authorize?: false)

    view |> element("#p0-reverse-site-enabled") |> render_click()

    refute reload(site, tenant).enabled
    assert has_element?(view, "#p0-reverse-site-enabled-label", "Not served")
  end

  test "Delete removes the site and closes the tab", %{conn: conn, tenant: tenant, site: site} do
    view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

    view |> element("#p0-reverse-site-delete-button") |> render_click()

    assert {:error, _not_found} =
             Ash.get(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "a key for another tenant's site does not open", %{conn: conn, site: site} do
    other = create_tenant()
    view = mount_workbench(conn, ReverseSiteItem.key(other.id, site.id))

    refute has_element?(view, "#workbench-tab-0-select")
  end

  describe "sign-in" do
    test "sets sign-in and its methods", %{conn: conn, tenant: tenant, site: site} do
      view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

      refute has_element?(view, "#p0-reverse-site-sign-in-methods")
      view |> element("#p0-reverse-site-sign-in-required") |> render_click()
      assert has_element?(view, "#p0-reverse-site-sign-in-methods")

      change(view, %{"sign_in_methods" => ["", "api_key"], "api_key_header" => "x-api-key"})
      view |> element("#wb-reverse-site-save") |> render_click()

      saved = reload(site, tenant)
      assert saved.sign_in == :required
      assert saved.sign_in_methods == [:api_key]
      assert saved.api_key_header == "x-api-key"
    end

    test "sets the headers of an existing client ID and secret", %{
      conn: conn,
      tenant: tenant,
      site: site
    } do
      view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))
      view |> element("#p0-reverse-site-sign-in-optional") |> render_click()
      refute has_element?(view, "#p0-reverse-site-client-id-header")

      change(view, %{"sign_in_methods" => ["", "client_secret"]})
      assert has_element?(view, "#p0-reverse-site-client-id-header[value=client-id]")
      refute has_element?(view, "#p0-reverse-site-client-secret-recorded")

      change(view, %{
        "sign_in_methods" => ["", "client_secret"],
        "client_id_header" => "client_id",
        "client_secret_header" => "client_secret",
        "upstream_checks_client_secret" => "true"
      })

      assert has_element?(view, "#p0-reverse-site-client-secret-recorded")
      view |> element("#wb-reverse-site-save") |> render_click()

      saved = reload(site, tenant)
      assert saved.sign_in_methods == [:client_secret]
      assert saved.client_id_header == "client_id"
      assert saved.client_secret_header == "client_secret"
      assert saved.upstream_checks_client_secret
    end

    test "sign-in by token needs a trusted issuer", %{conn: conn, tenant: tenant, site: site} do
      view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

      view |> element("#p0-reverse-site-sign-in-required") |> render_click()
      change(view, %{"sign_in_methods" => ["", "jwt"]})
      view |> element("#wb-reverse-site-save") |> render_click()

      assert has_element?(
               view,
               "#p0-reverse-site-error",
               "Pick at least one trusted issuer for sign-in by token"
             )

      assert reload(site, tenant).sign_in == :open
    end
  end

  test "the Sites page opens the editor for New and Edit", %{
    conn: conn,
    tenant: tenant,
    site: site
  } do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")

    assert_eventually(fn -> assert has_element?(view, "#edit-site-#{site.id}") end)

    # No Workbench runs beside a page under test: the open is queued for
    # the Workbench hook, in the page's tenant's key.
    view |> element("#edit-site-#{site.id}") |> render_click()
    assert_push_event(view, "workbench:open", %{item: key})
    assert key == ReverseSiteItem.key(tenant.id, site.id)

    view |> element("#new-reverse-site") |> render_click()
    assert_push_event(view, "workbench:open", %{item: new_key})
    assert new_key == ReverseSiteItem.key(tenant.id, :new)

    refute has_element?(view, "#reverse-site-form")
  end
end
