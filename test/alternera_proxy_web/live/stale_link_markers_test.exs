defmodule AlterneraProxyWeb.StaleLinkMarkersTest do
  @moduledoc """
  Some links are rendered into markup that never re-renders — stream rows are
  frozen when inserted, and the tenant switcher sits in a `phx-update="ignore"`
  region — so any URL baked into them is a snapshot of the page as it was at
  that moment. Expanding a row now rewrites the URL, which makes those
  snapshots go stale within seconds, and a stale one can carry a `tenant_id` or
  filters the user has since changed.

  `assets/js/hooks/live_link_urls.js` corrects those hrefs at click time, driven
  by the data attributes asserted here. Without the attribute the JS has nothing
  to hook onto, and the staleness comes back silently — hence these tests.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Marker User",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  test "tenant switcher links are rebuilt from the live URL at click time", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&time_range=60")
    render_async(view, 5_000)

    links =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find("a[data-tenant-switch]")

    assert links != [],
           "tenant switcher links must carry data-tenant-switch — the dropdown is " <>
             "phx-update=ignore, so its hrefs are fixed at mount"
  end

  test "the rendered href survives as a no-JS fallback", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&time_range=60")
    render_async(view, 5_000)

    href =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find("a[data-tenant-switch]")
      |> Floki.attribute("href")
      |> List.first()

    assert href =~ "tenant_id=",
           "the server-rendered href should still point at a usable tenant switch"

    assert href =~ tenant.id or href =~ "/monitor"
  end
end
