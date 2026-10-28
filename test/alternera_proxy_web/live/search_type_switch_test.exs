defmodule AlterneraProxyWeb.SearchTypeSwitchTest do
  @moduledoc """
  The traffic-type strip on the Search page: what a switch keeps, what it
  clears, what an unknown or foreign URL falls back to, and how saved
  searches are kept to their own type.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Search.QueryEncoder

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-type-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "the strip lists both types and HTTP is the default", %{conn: conn, user: user} do
    {:ok, view, _html} = live(log_in_user(conn, user), "/search")

    assert has_element?(view, "#search-type-tabs [data-tab-item]", "HTTP")
    assert has_element?(view, "#search-type-tabs [data-tab-item]", "WebSocket Messages")
    assert has_element?(view, "#filter-form input[name='filters[body]']")
    refute has_element?(view, "#filter-form input[name='filters[payload]']")
  end

  test "?search_type=websocket_messages renders the WebSocket form and empty state", %{
    conn: conn,
    user: user
  } do
    {:ok, view, html} = live(log_in_user(conn, user), "/search?search_type=websocket_messages")

    assert has_element?(view, "#filter-form input[name='filters[payload]']")
    assert has_element?(view, "#filter-form select[name='filters[direction]']")
    refute has_element?(view, "#filter-form input[name='filters[body]']")
    assert html =~ "No WebSocket messages found"
    assert html =~ "historical WebSocket messages"
    # The timeline offers the type's graphs, not HTTP's.
    assert has_element?(view, "button[aria-label='Timeline: Messages']")
    assert has_element?(view, "button[aria-label='Timeline: Bytes']")
    refute has_element?(view, "button[aria-label='Timeline: Status Codes']")
  end

  test "switching drops the other type's filters, sort and tree but keeps the range", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    path =
      "/search?url=shop&methods[]=POST&search_sort=status_code&search_dir=asc" <>
        "&search_group_by=method&time_range=1440&tenant_id=#{tenant.id}"

    {:ok, view, _html} = live(log_in_user(conn, user), path)
    assert input_value(view, "filters[url]") == "shop"

    render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
    new_path = assert_patch(view)

    assert new_path =~ "search_type=websocket_messages"
    assert new_path =~ "time_range=1440"
    assert new_path =~ "tenant_id=#{tenant.id}"
    refute new_path =~ "url="
    refute new_path =~ "methods"
    refute new_path =~ "search_sort"
    refute new_path =~ "search_group_by"

    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.search_type == "websocket_messages"
    assert assigns.filters["time_range"] == "1440"
    assert assigns.filters["payload"] == ""
    refute Map.has_key?(assigns.filters, "url") and assigns.filters["url"] != ""
    assert {:timestamp, :desc} == {assigns.sort_field, assigns.sort_direction}
    assert assigns.tree_group_keys == ["host", "path"]
    assert assigns.active_filter_count == 0
    # No search ran: the page waits for Search on the new type.
    refute assigns.search_loading
    assert assigns.displayed_count == 0
    assert selected_time_range(view) == "1440"
  end

  test "switching to the same type is a no-op and an unknown type is ignored", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(log_in_user(conn, user), "/search")

    render_click(view, "switch_search_type", %{"tab" => "http"})
    render_click(view, "switch_search_type", %{"tab" => "carrier_pigeon"})
    refute_patched(view)
    assert :sys.get_state(view.pid).socket.assigns.search_type == "http"
  end

  test "an unknown search_type in the URL shows HTTP", %{conn: conn, user: user} do
    {:ok, view, _html} = live(log_in_user(conn, user), "/search?search_type=bogus")
    assert has_element?(view, "#filter-form input[name='filters[body]']")
    assert :sys.get_state(view.pid).socket.assigns.search_type == "http"
  end

  test "an exchange_id link selects HTTP even on a WebSocket URL", %{conn: conn, user: user} do
    exchange_id = uuid_v7_for(~U[2026-08-08 10:52:07Z])

    {:ok, view, _html} =
      live(
        log_in_user(conn, user),
        "/search?search_type=websocket_messages&exchange_id=#{exchange_id}"
      )

    assert :sys.get_state(view.pid).socket.assigns.search_type == "http"
    assert input_value(view, "filters[id]") == exchange_id
    assert selected_time_range(view) == "custom"
  end

  test "stale HTTP view state on a WebSocket URL falls back instead of crashing", %{
    conn: conn,
    user: user
  } do
    http_tree =
      QueryEncoder.encode(%{
        "combinator" => "and",
        "not" => false,
        "enabled" => true,
        "conditions" => [
          %{"field" => "status_code", "operator" => "eq", "value" => "500", "enabled" => true}
        ],
        "groups" => []
      })

    path =
      "/search?search_type=websocket_messages&search_tab=advanced&search_sort=status_code" <>
        "&search_group_by=method,status&search_tree_sort=method&timeline_graph=status_codes" <>
        "&advanced_query=#{URI.encode_www_form(http_tree)}"

    {:ok, view, _html} = live(log_in_user(conn, user), path)
    assigns = :sys.get_state(view.pid).socket.assigns

    assert assigns.search_type == "websocket_messages"
    assert assigns.sort_field == :id
    assert assigns.tree_group_keys == ["host", "path"]
    assert assigns.tree_sort == :time
    assert assigns.timeline_graph == "messages"
    # The HTTP condition tree names a field this type has no column for.
    assert assigns.query_structure["conditions"] == []
  end

  test "the Load dialog lists only the current type's saved searches and refuses the other", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    http_saved =
      saved_search(tenant, user, "http", "http-only-#{System.unique_integer([:positive])}")

    ws_saved =
      saved_search(
        tenant,
        user,
        "websocket_messages",
        "ws-only-#{System.unique_integer([:positive])}"
      )

    {:ok, view, _html} =
      live(log_in_user(conn, user), "/search?search_type=websocket_messages&search_tab=advanced")

    view |> element("button[phx-click=show_load_dialog]") |> render_click()
    html = render(view)
    assert html =~ ws_saved.name
    refute html =~ http_saved.name

    render_click(view, "load_search", %{"id" => http_saved.id})
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.current_saved_search == nil
    assert assigns.search_type == "websocket_messages"

    render_click(view, "load_search", %{"id" => ws_saved.id})
    assert_patch(view)
    assert :sys.get_state(view.pid).socket.assigns.current_saved_search.id == ws_saved.id
  end

  defp saved_search(tenant, user, type, name) do
    AlterneraProxy.Search.SavedSearch
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: name,
        description: "",
        query_structure: %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "conditions" => [],
          "groups" => []
        },
        search_mode: "advanced",
        search_type: type,
        tenant_id: tenant.id,
        user_id: user.id,
        shared: false
      },
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp selected_time_range(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|select[name="filters[time_range]"] option[selected]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  defp input_value(view, name) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="#{name}"]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  defp uuid_v7_for(%DateTime{} = dt), do: AlterneraProxy.UUIDv7TestHelper.uuid7_from_datetime(dt)
end
