defmodule ReactiveProxyWeb.SearchExpansionPersistenceTest do
  @moduledoc """
  Tests that expanded-row state in the Search table and tree views is
  round-tripped through the URL (search_expanded / search_tree_expanded /
  search_tree_exchanges params), so it survives patches, navigation away and
  back, and full remounts — and that explicit new-search actions clear it.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-expansion-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "table view" do
    test "expanding a row patches the URL and a remount restores the expansion", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://persist.example.test/row"})

      conn = log_in_user(conn, user)
      # exchange_id deep link auto-executes the search so results are on screen
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "toggle_expand", %{"id" => exchange.id})
      path = assert_patch(view)
      assert path =~ "search_expanded=#{short_id(exchange.id)}"
      assert has_element?(view, "[data-row-id='#{exchange.id}'][data-expanded]")

      # Remount at the patched URL (what navigating away and back produces)
      {:ok, view2, _html} = live(conn, path)
      assert_row_rendered(view2, exchange.id)
      assert has_element?(view2, "[data-row-id='#{exchange.id}'][data-expanded]")
    end

    test "collapsing a row drops the URL param again", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://persist.example.test/collapse"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "toggle_expand", %{"id" => exchange.id})
      assert assert_patch(view) =~ "search_expanded="

      render_click(view, "toggle_expand", %{"id" => exchange.id})
      refute assert_patch(view) =~ "search_expanded="
      refute has_element?(view, "[data-row-id='#{exchange.id}'][data-expanded]")
    end

    test "an unrelated URL patch (details group toggle) keeps the row expanded", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://persist.example.test/modal"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "toggle_expand", %{"id" => exchange.id})
      assert_patch(view)

      # Collapsing a field group in the expanded details pushes its own patch;
      # the row must stay expanded through it.
      render_click(view, "toggle_details_group", %{"group" => "timing"})
      path = assert_patch(view)
      assert path =~ "details_collapsed=timing"
      assert path =~ "search_expanded=#{short_id(exchange.id)}"
      assert has_element?(view, "[data-row-id='#{exchange.id}'][data-expanded]")
    end

    test "current_uri tracks a details-group toggle, so links built from it are current", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # current_uri is what "back here" links embed. It used to be refreshed
      # only on a couple of handle_params branches, so after a details-group
      # toggle every link rendered afterwards pointed at a URL missing that
      # state — and, once expansion moved into the URL, missing the open rows.
      exchange = create_http_exchange(tenant, %{url: "https://uri.example.test/row"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "toggle_expand", %{"id" => exchange.id})
      assert_patch(view)

      render_click(view, "toggle_details_group", %{"group" => "timing"})
      assert_patch(view)

      current_uri = :sys.get_state(view.pid).socket.assigns.current_uri

      assert current_uri =~ "details_collapsed=timing",
             "current_uri must include the collapsed group"

      assert current_uri =~ "search_expanded=#{short_id(exchange.id)}",
             "current_uri must include the expanded row"
    end

    test "pressing Search clears the expansion state and its URL param", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://persist.example.test/clear"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "toggle_expand", %{"id" => exchange.id})
      assert assert_patch(view) =~ "search_expanded="

      render_click(view, "search", %{})
      refute assert_patch(view) =~ "search_expanded="
      refute has_element?(view, "[data-row-id='#{exchange.id}'][data-expanded]")
    end
  end

  describe "pruning to what is visible" do
    test "collapsing a group drops its leaves' ids from the URL", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Two exchanges under one host so the host group survives (a single
      # exchange collapses straight to a leaf with no group header).
      ex1 = create_http_exchange(tenant, %{url: "https://prune.example.test/one"})
      _ex2 = create_http_exchange(tenant, %{url: "https://prune.example.test/two"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{ex1.id}&url=prune.example.test")
      assert_row_rendered(view, ex1.id)

      render_click(view, "set_view_mode", %{"mode" => "tree"})
      assert_patch(view)

      host_toggle = group_toggle_selector([{"host", "prune.example.test"}])
      view |> element(host_toggle) |> render_click()
      assert_patch(view)

      view |> element("#search-tree-exchange-#{ex1.id}") |> render_click()
      assert assert_patch(view) =~ "search_tree_exchanges=#{short_id(ex1.id)}"

      # Collapsing the ancestor hides the leaf, so its id must leave the URL
      view |> element(host_toggle) |> render_click()
      path = assert_patch(view)
      refute path =~ "search_tree_exchanges"
      refute path =~ "search_tree_expanded"
    end

    test "switching to table view drops the tree params", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://switch.example.test/leaf"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "set_view_mode", %{"mode" => "tree"})
      assert_patch(view)

      # host+path grouping means the single exchange still sits under a host
      # group, so open it before the leaf is reachable.
      view
      |> element(group_toggle_selector([{"host", "switch.example.test"}]))
      |> render_click()

      assert_patch(view)

      view |> element("#search-tree-exchange-#{exchange.id}") |> render_click()
      assert assert_patch(view) =~ "search_tree_exchanges=#{short_id(exchange.id)}"

      render_click(view, "set_view_mode", %{"mode" => "table"})
      path = assert_patch(view)
      refute path =~ "search_tree_exchanges"
    end

    test "a stale id from another session is dropped once results land", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://stale.example.test/row"})
      stale_id = "019ff218-f7d1-7ede-9a2f-3a269da6673a"

      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/search?exchange_id=#{exchange.id}&search_expanded=#{stale_id}")

      assert_row_rendered(view, exchange.id)

      # The stale row is not in the result set, so it must not survive in the URL
      path = assert_patch(view)
      refute path =~ stale_id
    end
  end

  describe "sort" do
    test "sorting is persisted and a reload keeps both the order and the expansion", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://sortkeep.example.test/row"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "toggle_expand", %{"id" => exchange.id})
      assert_patch(view)

      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      path = assert_patch(view)
      assert path =~ "search_sort=response_time_us"
      assert path =~ "search_dir=asc"

      # An active asc column offers "desc" as its next click; an inactive one
      # offers "asc". So this asserts the sort really was restored, not reset.
      assert next_sort_direction(view, "response_time_us") == "desc"

      {:ok, view2, _html} = live(conn, path)
      assert_row_rendered(view2, exchange.id)

      assert next_sort_direction(view2, "response_time_us") == "desc",
             "expected the response_time_us/asc sort to survive the reload"

      assert has_element?(view2, "[data-row-id='#{exchange.id}'][data-expanded]")
    end

    test "the sort survives a reload that lands on an empty grid, then Search", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Without filters a reload deliberately shows no results until Search is
      # pressed — the remembered sort has to survive that round trip, or it is
      # thrown away exactly when the rows finally appear.
      exchange = create_http_exchange(tenant, %{url: "https://presssearch.example.test/row"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      render_click(view, "search", %{})
      assert_patch(view)
      assert_row_rendered(view, exchange.id)

      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      path = assert_patch(view)
      assert path =~ "search_sort=response_time_us"

      {:ok, view2, _html} = live(conn, path)
      assert next_sort_direction(view2, "response_time_us") == "desc"

      render_click(view2, "search", %{})
      assert_patch(view2)
      assert_row_rendered(view2, exchange.id)

      assert next_sort_direction(view2, "response_time_us") == "desc",
             "pressing Search discarded the remembered sort"
    end

    test "loading a saved search resets the sort to the default", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://savedsort.example.test/row"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      assert_patch(view)
      assert next_sort_direction(view, "response_time_us") == "desc"

      # A saved search brings its own query, so the previous order goes with the
      # query it belonged to.
      saved =
        ReactiveProxy.Search.SavedSearch
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "sorted-#{System.unique_integer([:positive])}",
            description: "",
            query_structure: %{"comb" => "and", "cond" => [], "enabled" => true, "g" => []},
            search_mode: "simple",
            tenant_id: tenant.id,
            user_id: user.id,
            shared: false
          },
          actor: user
        )
        |> Ash.create!(tenant: tenant.id)

      render_click(view, "load_search", %{"id" => saved.id})
      assert_patch(view)

      assert next_sort_direction(view, "response_time_us") == "asc",
             "expected the saved search to restore the default sort"
    end

    test "an expanded row keeps its position in the sorted page after a reload", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Distinct timestamps so the default (requested_at desc) order is strict.
      newest = create_http_exchange(tenant, %{url: "https://order.example.test/newest"})
      Process.sleep(5)
      middle = create_http_exchange(tenant, %{url: "https://order.example.test/middle"})
      Process.sleep(5)
      oldest = create_http_exchange(tenant, %{url: "https://order.example.test/oldest"})

      conn = log_in_user(conn, user)
      # Filter by URL only — an exchange_id deep link would narrow the result
      # set to that single row, and there would be no order to preserve.
      {:ok, view, _html} = live(conn, "/search?url=order.example.test&time_range=60")
      assert_row_rendered(view, middle.id)

      # Expand the middle row: it must not jump to the bottom of the list.
      render_click(view, "toggle_expand", %{"id" => middle.id})
      path = assert_patch(view)

      {:ok, view2, _html} = live(conn, path)
      assert_row_rendered(view2, middle.id)

      html = render(view2)

      assert row_order(html, [oldest.id, middle.id, newest.id]) or
               row_order(html, [newest.id, middle.id, oldest.id]),
             "expanded row was moved out of its sorted position"
    end
  end

  describe "tree view" do
    test "group and leaf expansion patch the URL and a remount restores both", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://tree-persist.example.test/leaf"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")
      assert_row_rendered(view, exchange.id)

      render_click(view, "set_view_mode", %{"mode" => "tree"})
      assert_patch(view)

      # Expand the host group
      host_toggle = group_toggle_selector([{"host", "tree-persist.example.test"}])
      view |> element(host_toggle) |> render_click()
      path = assert_patch(view)
      assert path =~ "search_tree_expanded="

      # Expand the leaf → details render
      leaf = "#search-tree-exchange-#{exchange.id}"
      view |> element(leaf) |> render_click()
      path = assert_patch(view)
      assert path =~ "search_tree_exchanges=#{short_id(exchange.id)}"
      assert has_element?(view, "#search-tree-exchange-details-#{exchange.id}")

      # Remount at the patched URL: group open, leaf details restored
      {:ok, view2, _html} = live(conn, path)
      assert_row_rendered(view2, exchange.id)
      assert has_element?(view2, leaf)
      assert has_element?(view2, "#search-tree-exchange-details-#{exchange.id}")
    end
  end

  # -- Helpers --

  # The URL carries only the last 12 hex characters of a row id — enough to tell
  # the loaded page's rows apart. Spelled out here rather than called from
  # ExpansionIds so the assertion checks the rule instead of mirroring it.
  defp short_id(id), do: id |> to_string() |> String.slice(-12, 12)

  # The deep-link search runs in an async task; poll until its results land.
  # Matches the row marker, not a bare id — the id also appears in the Exchange
  # ID filter input, which would make a bare match succeed with zero results.
  defp assert_row_rendered(view, exchange_id, tries \\ 50) do
    if row_present?(render(view), exchange_id) do
      :ok
    else
      if tries == 0 do
        flunk("exchange #{exchange_id} never appeared in the view")
      else
        Process.sleep(20)
        assert_row_rendered(view, exchange_id, tries - 1)
      end
    end
  end

  # The direction a column header would send on its next click. The active
  # column offers the opposite of the current direction; every other column
  # offers "asc", so this doubles as "is this column the active sort".
  defp next_sort_direction(view, field) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find("[phx-click=sort][phx-value-field=#{field}]")
    |> Floki.attribute("phx-value-direction")
    |> List.first()
  end

  # True when the given exchange ids appear in this order in the rendered page.
  defp row_order(html, ids) do
    positions =
      Enum.map(ids, fn id ->
        case :binary.match(html, "data-row-id=\"#{id}\"") do
          {pos, _} -> pos
          :nomatch -> nil
        end
      end)

    Enum.all?(positions, &is_integer/1) and positions == Enum.sort(positions)
  end

  defp row_present?(html, exchange_id) do
    html =~ "data-row-id=\"#{exchange_id}\"" or
      html =~ "search-tree-exchange-#{exchange_id}"
  end

  # Mirrors SearchLive's content-keyed tree path segments (phash2 of {key, value}).
  defp group_toggle_selector(key_values) do
    path =
      Enum.map_join(key_values, "-", fn {key, value} ->
        "g" <> Integer.to_string(:erlang.phash2({key, value}, 1_000_000_000), 36)
      end)

    "#search-tree-group-toggle-#{path}"
  end

  defp create_http_exchange(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com",
      status_code: 200,
      response_time_us: 100,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    }

    attrs = Map.merge(default_attrs, attrs)

    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
