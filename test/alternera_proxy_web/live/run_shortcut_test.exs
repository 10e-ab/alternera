defmodule AlterneraProxyWeb.RunShortcutTest do
  @moduledoc """
  Cmd/Ctrl+Enter clicks the first visible [data-run-shortcut] button
  (`keyboard_shortcuts.js`). A page, mode or panel state showing none has a
  shortcut that silently does nothing, and Search must mark only its own
  button.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.Component
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.Components.FilterActions

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "run-shortcut-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  defp run_buttons(view) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("[data-run-shortcut]")
  end

  test "every Refresh component is marked, full size and compact" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.refresh_button phx-click="refresh" />
      <.refresh_button compact phx-click="refresh" />
      """)

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("button[data-run-shortcut]")
           |> Enum.count() ==
             2
  end

  test "simple search marks one button, open and collapsed", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search")

    assert has_element?(view, "#filter-form [data-run-shortcut]")
    assert Enum.count(run_buttons(view)) == 1

    view |> element("button[phx-click='toggle_simple_search']") |> render_click()

    assert has_element?(view, "[data-run-shortcut][phx-click='search']")
    assert Enum.count(run_buttons(view)) == 1
  end

  test "advanced search marks one button, open and collapsed", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search")
    view |> element("button[aria-label='Search: Advanced']") |> render_click()

    assert has_element?(view, "#advanced-time-filter [data-run-shortcut]")
    assert Enum.count(run_buttons(view)) == 1

    view |> with_target("#advanced-search-tab") |> render_click("toggle_advanced_search")

    assert has_element?(view, "[data-run-shortcut][phx-click='advanced_search']")
    assert Enum.count(run_buttons(view)) == 1
  end

  test "the Tests list's Refresh is marked", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests")
    assert has_element?(view, "button[data-run-shortcut][phx-click='refresh_list']")
  end
end
