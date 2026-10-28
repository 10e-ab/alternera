defmodule AlterneraProxyWeb.SearchTreeViewTest do
  @moduledoc """
  Tests for the Search view tree mode (`?search_view=tree`).

  Covers the view-mode toggle, in-memory grouping ("Organize by" pill bar),
  tree sort (Time / URL / Method / Status + asc/desc toggle), single-exchange
  collapse at the last grouping
  level, error-count pills, and the tree-mode page size (1000 vs the
  table's 20).

  Results are loaded via the `set_view_mode` event, which reloads the
  current result set synchronously (skip_timeline path) — no async search
  task to await.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-tree-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "view mode toggle" do
    test "default is table mode", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      assert has_element?(view, "#search-table-view")
      refute has_element?(view, "#search-tree-view")
      assert has_element?(view, "#search-view-toggle-tree")
      assert has_element?(view, "#search-view-toggle-table")
    end

    test "?search_view=tree renders tree mode with default group pills", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?search_view=tree")

      assert has_element?(view, "#search-tree-view")
      refute has_element?(view, "#search-table-view")

      # Default grouping pills: host + path
      assert has_element?(view, "#search-group-by-keys #search-remove-group-key-host")
      assert has_element?(view, "#search-group-by-keys #search-remove-group-key-path")

      # Tree sort select present
      assert has_element?(view, "#search-tree-sort-form select[name=sort]")
    end

    test "toggling the view mode patches the URL and switches rendering", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      create_http_exchange(tenant, %{url: "https://toggle.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      render_click(view, "set_view_mode", %{"mode" => "tree"})
      path = assert_patch(view)
      assert path =~ "search_view=tree"
      assert has_element?(view, "#search-tree-view")
      refute has_element?(view, "#search-table-view")

      render_click(view, "set_view_mode", %{"mode" => "table"})
      path = assert_patch(view)
      refute path =~ "search_view=tree"
      assert has_element?(view, "#search-table-view")
      refute has_element?(view, "#search-tree-view")
    end
  end

  describe "grouping" do
    test "two hosts produce two depth-0 groups with correct counts; expanding reveals children",
         %{conn: conn, user: user, tenant: tenant} do
      # host-a: 2 exchanges sharing a path + 1 solo path; host-b: 1 exchange
      create_http_exchange(tenant, %{url: "https://host-a.example.test/shared?q=1"})
      create_http_exchange(tenant, %{url: "https://host-a.example.test/shared?q=2"})
      create_http_exchange(tenant, %{url: "https://host-a.example.test/solo"})
      create_http_exchange(tenant, %{url: "https://host-b.example.test/only"})

      view = mount_tree(conn, user)

      host_a_toggle = group_toggle_selector([{"host", "host-a.example.test"}])
      host_b_toggle = group_toggle_selector([{"host", "host-b.example.test"}])

      assert has_element?(view, host_a_toggle)
      assert has_element?(view, host_b_toggle)

      assert group_count(view, host_a_toggle) == "3"
      assert group_count(view, host_b_toggle) == "1"

      # Children are hidden until the group is expanded
      shared_toggle =
        group_toggle_selector([{"host", "host-a.example.test"}, {"path", "/shared"}])

      refute has_element?(view, shared_toggle)

      view |> element(host_a_toggle) |> render_click()

      # Path-level group for the shared path (2 exchanges)
      assert has_element?(view, shared_toggle)
      assert group_count(view, shared_toggle) == "2"

      # Expanding the path group reveals its two leaves
      view |> element(shared_toggle) |> render_click()
      html = render(view)

      leaf_count =
        html
        |> Floki.parse_fragment!()
        |> Floki.find("[id^='search-tree-exchange-']")
        |> Enum.reject(fn el ->
          id = el |> Floki.attribute("id") |> List.first()
          String.starts_with?(id, "search-tree-exchange-details-")
        end)
        |> length()

      # /shared leaves (2) + the collapsed /solo leaf (see single-exchange collapse)
      assert leaf_count == 3
    end

    test "single-exchange collapse at the last grouping level", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://solo-host.example.test/lonely"})

      view = mount_tree(conn, user)

      host_toggle = group_toggle_selector([{"host", "solo-host.example.test"}])
      view |> element(host_toggle) |> render_click()

      # The path level would contain exactly one exchange, so the leaf renders
      # directly — no path group header.
      refute has_element?(
               view,
               group_toggle_selector([{"host", "solo-host.example.test"}, {"path", "/lonely"}])
             )

      assert has_element?(view, "#search-tree-exchange-#{exchange.id}")
    end

    test "host grouping is case-insensitive", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      create_http_exchange(tenant, %{url: "https://API.Example.test/a"})
      create_http_exchange(tenant, %{url: "https://api.example.test/b"})

      view = mount_tree(conn, user)

      host_toggle = group_toggle_selector([{"host", "api.example.test"}])
      assert has_element?(view, host_toggle)
      assert group_count(view, host_toggle) == "2"
    end

    test "organize by url groups query-stripped URLs", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Same URL with different query strings → one url group; distinct URL → another
      create_http_exchange(tenant, %{url: "https://urls.example.test/api/items?page=1"})
      create_http_exchange(tenant, %{url: "https://urls.example.test/api/items?page=2"})
      create_http_exchange(tenant, %{url: "https://urls.example.test/api/other?x=1"})

      view = mount_tree(conn, user)

      # Replace host+path grouping with url only
      view |> element("#search-remove-group-key-host") |> render_click()
      assert_patch(view)
      view |> element("#search-remove-group-key-path") |> render_click()
      assert_patch(view)
      view |> element("#search-add-group-key-form") |> render_change(%{"key" => "url"})
      path = assert_patch(view)
      assert path =~ "search_group_by=url"

      items_toggle =
        group_toggle_selector([{"url", "https://urls.example.test/api/items"}])

      assert has_element?(view, items_toggle)
      assert group_count(view, items_toggle) == "2"

      # The distinct URL has one exchange → single-exchange collapse, no group
      refute has_element?(
               view,
               group_toggle_selector([{"url", "https://urls.example.test/api/other"}])
             )
    end

    test "removing all group keys renders a flat leaf list", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex1 = create_http_exchange(tenant, %{url: "https://flat-a.example.test/x"})
      ex2 = create_http_exchange(tenant, %{url: "https://flat-b.example.test/y"})

      view = mount_tree(conn, user)

      view |> element("#search-remove-group-key-path") |> render_click()
      assert_patch(view)
      view |> element("#search-remove-group-key-host") |> render_click()
      path = assert_patch(view)
      assert path =~ "search_group_by=none"

      assert has_element?(view, "#search-tree-exchange-#{ex1.id}")
      assert has_element?(view, "#search-tree-exchange-#{ex2.id}")
    end
  end

  describe "tree sort" do
    test "time sorts groups newest-first; the direction toggle flips it", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # alpha is created FIRST (older id), beta LAST (newer id)
      create_http_exchange(tenant, %{url: "https://alpha.example.test/a"})
      create_http_exchange(tenant, %{url: "https://beta.example.test/b"})

      view = mount_tree(conn, user)

      # Default sort is :time desc — beta (newest) first
      assert group_order(view, "beta.example.test", "alpha.example.test")

      # Flip to ascending — oldest first
      view |> element("#search-tree-sort-dir") |> render_click()
      path = assert_patch(view)
      assert path =~ "search_tree_dir=asc"
      assert group_order(view, "alpha.example.test", "beta.example.test")

      # And back to descending (default → param dropped)
      view |> element("#search-tree-sort-dir") |> render_click()
      path = assert_patch(view)
      refute path =~ "search_tree_dir"
      assert group_order(view, "beta.example.test", "alpha.example.test")
    end

    test "url, method, and status sorts order leaves by the field", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Creation order (= time order) differs from every field order below.
      ex1 =
        create_http_exchange(tenant, %{
          url: "https://sorted.example.test/zebra",
          method: "POST",
          status_code: 200
        })

      ex2 =
        create_http_exchange(tenant, %{
          url: "https://sorted.example.test/alpha",
          method: "GET",
          status_code: 500
        })

      ex3 =
        create_http_exchange(tenant, %{
          url: "https://sorted.example.test/mango",
          method: "DELETE",
          status_code: 404
        })

      view = mount_tree(conn, user)
      view |> element(group_toggle_selector([{"host", "sorted.example.test"}])) |> render_click()
      # Expanding a group persists expansion state in the URL
      assert_patch(view)

      # Default :time — newest first
      assert leaf_order(view, [ex3, ex2, ex1])

      for {sort, expected} <- [
            {"url", [ex2, ex3, ex1]},
            {"method", [ex3, ex2, ex1]},
            {"status", [ex1, ex3, ex2]}
          ] do
        view |> element("#search-tree-sort-form") |> render_change(%{"sort" => sort})
        path = assert_patch(view)
        assert path =~ "search_tree_sort=#{sort}"
        assert leaf_order(view, expected), "wrong leaf order for sort=#{sort}"
      end

      # Direction toggle reverses the field sort (status asc → desc)
      view |> element("#search-tree-sort-dir") |> render_click()
      path = assert_patch(view)
      assert path =~ "search_tree_dir=desc"
      assert leaf_order(view, [ex2, ex3, ex1])

      # Choosing another sort resets to that sort's default direction (asc)
      view |> element("#search-tree-sort-form") |> render_change(%{"sort" => "url"})
      path = assert_patch(view)
      refute path =~ "search_tree_dir"
      assert leaf_order(view, [ex2, ex3, ex1])

      # Flat list (no group keys) applies the same leaf sort — back on :status
      view |> element("#search-tree-sort-form") |> render_change(%{"sort" => "status"})
      assert_patch(view)
      view |> element("#search-remove-group-key-host") |> render_click()
      assert_patch(view)
      view |> element("#search-remove-group-key-path") |> render_click()
      assert_patch(view)
      assert leaf_order(view, [ex1, ex3, ex2])
    end

    test "host and path sorts order leaves by URL parts", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Same path on different hosts + differing paths: host order and path
      # order disagree with each other and with time order.
      ex1 = create_http_exchange(tenant, %{url: "https://zeta.example.test/aaa"})
      ex2 = create_http_exchange(tenant, %{url: "https://mid.example.test/zzz"})
      ex3 = create_http_exchange(tenant, %{url: "https://alpha.example.test/mmm"})

      view = mount_tree(conn, user)

      # Flat list so leaf sorting is isolated from grouping
      view |> element("#search-remove-group-key-host") |> render_click()
      assert_patch(view)
      view |> element("#search-remove-group-key-path") |> render_click()
      assert_patch(view)

      view |> element("#search-tree-sort-form") |> render_change(%{"sort" => "host"})
      assert_patch(view)
      assert leaf_order(view, [ex3, ex2, ex1])

      view |> element("#search-tree-sort-form") |> render_change(%{"sort" => "path"})
      assert_patch(view)
      assert leaf_order(view, [ex1, ex3, ex2])
    end
  end

  describe "group key management" do
    test "add, remove, and reorder group keys update the grouping", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      create_http_exchange(tenant, %{method: "GET", url: "https://keys.example.test/a"})
      create_http_exchange(tenant, %{method: "POST", url: "https://keys.example.test/a"})

      view = mount_tree(conn, user)

      # Remove "path" → grouping by host only
      view |> element("#search-remove-group-key-path") |> render_click()
      path = assert_patch(view)
      assert path =~ "search_group_by=host"
      refute has_element?(view, "#search-remove-group-key-path")

      # Add "method" via the "+ Add level" select → host > method
      view |> element("#search-add-group-key-form") |> render_change(%{"key" => "method"})
      path = assert_patch(view)
      assert path =~ URI.encode_www_form("host,method")
      assert has_element?(view, "#search-remove-group-key-method")

      host_toggle = group_toggle_selector([{"host", "keys.example.test"}])
      view |> element(host_toggle) |> render_click()
      # Expanding a group persists expansion state in the URL
      assert_patch(view)

      # method groups exist under the host group... each has one exchange at the
      # last level → collapsed to leaves. Reorder instead to method > host: both
      # exchanges differ by method so depth-0 groups become GET/POST.
      render_click(view, "reorder_group_keys", %{"from" => 0, "to" => 1})
      path = assert_patch(view)
      assert path =~ URI.encode_www_form("method,host")

      get_toggle = group_toggle_selector([{"method", "GET"}])
      post_toggle = group_toggle_selector([{"method", "POST"}])
      assert has_element?(view, get_toggle)
      assert has_element?(view, post_toggle)
      assert group_count(view, get_toggle) == "1"
      assert group_count(view, post_toggle) == "1"
    end

    test "reorder_group_keys ignores malformed client payloads", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      create_http_exchange(tenant, %{url: "https://robust.example.test/a"})

      view = mount_tree(conn, user)

      # Client-controlled payloads must never crash the LiveView
      render_click(view, "reorder_group_keys", %{"from" => "x", "to" => "0"})
      render_click(view, "reorder_group_keys", %{"from" => "-1", "to" => "0"})
      render_click(view, "reorder_group_keys", %{"from" => "0", "to" => "junk"})

      # Still alive, grouping unchanged
      assert has_element?(view, "#search-remove-group-key-host")
      assert has_element?(view, "#search-remove-group-key-path")
    end
  end

  describe "error counts" do
    test "error pill appears for a group containing a >=400 response", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      create_http_exchange(tenant, %{url: "https://err.example.test/ok", status_code: 200})
      create_http_exchange(tenant, %{url: "https://err.example.test/boom", status_code: 500})
      create_http_exchange(tenant, %{url: "https://clean.example.test/ok", status_code: 200})

      view = mount_tree(conn, user)

      err_toggle = group_toggle_selector([{"host", "err.example.test"}])
      clean_toggle = group_toggle_selector([{"host", "clean.example.test"}])

      assert element_text(view, "#{err_toggle} .search-tree-error-count") == "1"
      refute has_element?(view, "#{clean_toggle} .search-tree-error-count")
    end
  end

  describe "tree page size" do
    test "tree mode loads up to 1000 results in one page (>20 all render)", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      for i <- 1..25 do
        create_http_exchange(tenant, %{url: "https://bulk.example.test/item-#{i}"})
      end

      view = mount_tree(conn, user)

      host_toggle = group_toggle_selector([{"host", "bulk.example.test"}])

      # All 25 loaded into the single host group — a 20-row table page could
      # never produce this count.
      assert group_count(view, host_toggle) == "25"

      # Single page: no next-page control
      refute has_element?(view, "button[phx-click=next_page]")
    end
  end

  describe "leaf expansion" do
    test "clicking a leaf loads and renders the full exchange details", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_http_exchange(tenant, %{url: "https://leaf.example.test/detail"})

      view = mount_tree(conn, user)

      host_toggle = group_toggle_selector([{"host", "leaf.example.test"}])
      view |> element(host_toggle) |> render_click()

      leaf = "#search-tree-exchange-#{exchange.id}"
      assert has_element?(view, leaf)
      refute has_element?(view, "#search-tree-exchange-details-#{exchange.id}")

      view |> element(leaf) |> render_click()
      assert has_element?(view, "#search-tree-exchange-details-#{exchange.id}")

      # Collapse again
      view |> element(leaf) |> render_click()
      refute has_element?(view, "#search-tree-exchange-details-#{exchange.id}")
    end
  end

  # -- Helpers --

  # Mounts /search and switches to tree mode via the toggle, which loads the
  # current result set synchronously.
  defp mount_tree(conn, user) do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search")
    render_click(view, "set_view_mode", %{"mode" => "tree"})
    assert_patch(view)
    view
  end

  # Mirrors SearchLive's content-keyed path segments so tests can address
  # group toggles by their logical {key, value} chain.
  defp tree_path(key_values) do
    Enum.map_join(key_values, "-", fn {key, value} ->
      "g" <> Integer.to_string(:erlang.phash2({key, value}, 1_000_000_000), 36)
    end)
  end

  defp group_toggle_selector(key_values) do
    "#search-tree-group-toggle-#{tree_path(key_values)}"
  end

  defp group_count(view, toggle_selector) do
    element_text(view, "#{toggle_selector} .search-tree-count")
  end

  defp element_text(view, selector) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(selector)
    |> Floki.text()
    |> String.trim()
  end

  # Asserts that the group header for `first` renders before the one for `second`.
  defp group_order(view, first, second) do
    html = render(view)
    {first_pos, _} = :binary.match(html, first)
    {second_pos, _} = :binary.match(html, second)
    first_pos < second_pos
  end

  # True when the leaf rows for the given exchanges render in that order.
  defp leaf_order(view, exchanges) do
    html = render(view)

    positions =
      Enum.map(exchanges, fn exchange ->
        {pos, _} = :binary.match(html, "search-tree-exchange-#{exchange.id}")
        pos
      end)

    positions == Enum.sort(positions)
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

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
