defmodule AlterneraWeb.SidebarTest do
  @moduledoc """
  The sidebar (`Components.Sidebar`) and the bar over the page: the main menu
  in groups, Alerts with its count, the foot with Settings, Admin, Docs, the
  user's menu and Fold sidebar, and a page's own sections in place of the
  main menu. Each G shortcut sits on exactly one link, so
  `keyboard_shortcuts.js` finds one target.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "sidebar-#{System.unique_integer([:positive])}@test.com",
        name: "Grace Hopper",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  test "the main menu is grouped, each entry with its name, icon and tooltip", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    groups =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#main-nav-links h2")
      |> Enum.map(&LazyHTML.text/1)

    assert groups == ["Traffic", "Build", "Landscape", "Operations"]

    for {label, shortcut} <- [
          {"Live", "G L"},
          {"Search", "G S"},
          {"Tests", "G T"},
          {"Pipelines", "G P"},
          {"Systems", "G Y"},
          {"Specs", "G W"}
        ] do
      link = ~s(#main-nav-links a[data-shortcut="#{shortcut}"][title="#{label}"])
      assert has_element?(view, link, label)
      assert has_element?(view, link <> " [class*=hero-]")
    end
  end

  test "each shortcut is on one link", %{conn: conn} do
    for path <- ["/monitor", "/settings"] do
      {:ok, view, _html} = live(conn, path)
      page = view |> render() |> LazyHTML.from_document()

      for shortcut <- ["G L", "G S", "G T", "G P", "G Y", "G E", "G W", "G D", "G ,"] do
        matches =
          page |> LazyHTML.query(~s(header a[data-shortcut="#{shortcut}"])) |> Enum.count()

        assert matches == 1, "#{shortcut} is on #{matches} links on #{path}"
      end
    end
  end

  test "the page's section is marked active, and named in the page's bar", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert has_element?(view, ~s(#main-nav-links a[aria-current="page"]), "Live")
    assert has_element?(view, "#page-bar", "Live")

    {:ok, view, _html} = live(conn, "/alerts")

    assert has_element?(
             view,
             ~s(#header-alerts[aria-current="page"][data-shortcut="G E"]),
             "Alerts"
           )
  end

  test "the foot holds Settings, Docs, the user's menu and Fold sidebar", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    refute has_element?(view, ~s(#main-nav-links a[data-shortcut="G ,"]))
    assert has_element?(view, ~s(.alternera-sidebar-foot a[data-shortcut="G ,"]), "Settings")
    assert has_element?(view, ~s(#header-docs[data-shortcut="G D"]))
    assert has_element?(view, "#sidebar-fold[aria-expanded]", "Fold sidebar")

    assert has_element?(view, "#header-user-button .alternera-header-avatar", "GH")
    assert has_element?(view, "#header-user-button", "Grace Hopper")
    assert has_element?(view, ~s(#header-user-menu button[data-phx-theme="dark"]))
    assert has_element?(view, ~s(#header-user-menu a#header-sign-out[data-method="delete"]))
  end

  test "folded, a section someone changed keeps a mark and says who in its tooltip" do
    import Phoenix.Component, only: [sigil_H: 2]
    import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.side_nav id="nav" active="one">
        <:tab id="one" label="One" group="" icon="hero-eye" />
        <:tab id="two" label="Two" group="" icon="hero-eye" changed="Ada" />
      </.side_nav>
      """)

    page = LazyHTML.from_fragment(html)

    assert page |> LazyHTML.query("#nav-one") |> LazyHTML.attribute("title") == ["One"]

    assert page |> LazyHTML.query("#nav-two") |> LazyHTML.attribute("title") ==
             ["Two: Ada changed this"]

    # What the page's bar shows is the name alone.
    assert page |> LazyHTML.query("#nav-two") |> LazyHTML.attribute("data-label") == ["Two"]
    assert page |> LazyHTML.query("#nav-one .hero-pencil-solid") |> Enum.empty?()
    refute page |> LazyHTML.query("#nav-two .hero-pencil-solid") |> Enum.empty?()
  end

  test "a page without sections shows the main menu alone", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert has_element?(view, ~s(#app-sidebar[data-view="menu"]))
    refute has_element?(view, "#page-sections")
    refute has_element?(view, "#sidebar-page-sections")
  end

  test "a page's sections take the main menu's place, with a way back", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    assert has_element?(view, ~s(#app-sidebar[data-view="sections"]))
    assert has_element?(view, "#page-sections .alternera-sidebar-title", "Settings")
    assert has_element?(view, ~s(#sidebar-main-menu[data-sidebar-view="menu"]), "Main menu")

    assert has_element?(
             view,
             ~s(#sidebar-page-sections[data-sidebar-view="sections"]),
             "Settings"
           )

    # The main menu stays in the page, for the shortcuts and the palette.
    assert has_element?(view, ~s(#main-nav-links[data-palette-collapsed] a[data-shortcut="G L"]))

    assert has_element?(view, ~s(#settings-nav-preferences[aria-current="page"]))
    view |> element("#page-sections #settings-nav-password") |> render_click()
    assert has_element?(view, ~s(#settings-nav-password[aria-current="page"]))
  end
end
