defmodule AlterneraProxyWeb.SearchRunShortcutTest do
  @moduledoc """
  The SearchRunShortcut hook clicks the [data-search-run] button, and leaves a
  field alone unless it sits inside [data-search-panel]. Exactly one button
  must carry the marker in each mode and panel state, or Cmd+Enter does
  nothing, or the wrong thing.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-shortcut-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  defp run_buttons(view) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("[data-search-run]")
  end

  test "the page mounts the hook", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search")
    assert has_element?(view, "#search-run-shortcut[phx-hook='SearchRunShortcut']")
  end

  test "simple search marks one button, open and collapsed", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search")

    assert has_element?(view, "[data-search-panel] #filter-form")
    assert Enum.count(run_buttons(view)) == 1

    view |> element("button[phx-click='toggle_simple_search']") |> render_click()

    assert has_element?(view, "[data-search-panel] [data-search-run][phx-click='search']")
    assert Enum.count(run_buttons(view)) == 1
  end

  test "advanced search marks one button, open and collapsed", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search")
    view |> element("button[aria-label='Search: Advanced']") |> render_click()

    assert has_element?(view, "[data-search-panel] #advanced-time-filter [data-search-run]")
    assert Enum.count(run_buttons(view)) == 1

    view |> with_target("#advanced-search-tab") |> render_click("toggle_advanced_search")

    assert has_element?(view, "[data-search-panel] [data-search-run]")
    assert Enum.count(run_buttons(view)) == 1
  end
end
