defmodule AlterneraWeb.HeaderLayoutTest do
  @moduledoc """
  The header (`Layouts.app`): the sections as named links after the logo,
  Alerts among them with its count, then on the right the tenant and
  environment chip, the tools, Settings, Admin, help, and the menu under the user's initials
  with the theme and Sign out. Each G shortcut sits on exactly one link, so
  `keyboard_shortcuts.js` finds one target, and the copies of a link (More's,
  the phone menu's) stay out of the palette.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "header-#{System.unique_integer([:positive])}@test.com",
        name: "Grace Hopper",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  test "sections carry their names and one link per shortcut", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    for {label, shortcut} <- [
          {"Live", "G L"},
          {"Search", "G S"},
          {"Tests", "G T"},
          {"Pipelines", "G P"},
          {"Systems", "G Y"},
          {"Specs", "G W"}
        ] do
      assert has_element?(view, ~s(#main-nav-links a[data-shortcut="#{shortcut}"]), label)
    end

    html = render(view)

    for shortcut <- ["G L", "G S", "G T", "G P", "G Y", "G E", "G W", "G D", "G ,"] do
      matches =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query(~s(header a[data-shortcut="#{shortcut}"]))
        |> Enum.count()

      assert matches == 1, "#{shortcut} is on #{matches} links"
    end
  end

  test "the page's section is marked active", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert has_element?(
             view,
             ~s(#main-nav-links a.alternera-nav-link-active[aria-current="page"]),
             "Live"
           )
  end

  test "Settings sits in the bar, outside the sections", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert has_element?(view, ~s(header a.alternera-nav-compact[data-shortcut="G ,"]), "Settings")
    refute has_element?(view, ~s(#main-nav-links a[data-shortcut="G ,"]))
    assert has_element?(view, ~s(#main-nav-links a[href^="/settings"][data-palette-exclude]))
  end

  test "Alerts is a named section, marked active on its page", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert has_element?(
             view,
             ~s(#main-nav-links a#header-alerts[href^="/alerts"][data-shortcut="G E"]),
             "Alerts"
           )

    {:ok, view, _html} = live(conn, "/alerts")
    assert has_element?(view, "#header-alerts.alternera-nav-link-active")
  end

  test "the menu under the initials holds the theme and Sign out", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert has_element?(view, "#header-user-button .alternera-header-avatar", "GH")
    refute has_element?(view, ~s(#header-user-menu a[href^="/settings"]))
    assert has_element?(view, ~s(#header-user-menu button[data-phx-theme="dark"]))
    assert has_element?(view, ~s(#header-user-menu a#header-sign-out[data-method="delete"]))
    assert has_element?(view, ~s(#header-docs[data-shortcut="G D"]))
  end

  test "More's copies of a section stay out of the palette", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert has_element?(view, ~s(#main-nav-more a[href^="/systems"][data-palette-exclude]))
    refute has_element?(view, ~s(#main-nav-more a[data-shortcut]))
  end
end
