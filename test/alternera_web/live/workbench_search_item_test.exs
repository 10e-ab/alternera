defmodule AlterneraWeb.WorkbenchSearchItemTest do
  @moduledoc """
  A search in a Workbench tab (`Workbench.SearchItem`, `SearchTabLive`):
  opened from the Search page with the rows found, searched and changed in
  the tab, kept as filters alone, and its rows' Open, beside it in a split.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.MaskingFixtures
  alias Alternera.SettingsCache
  alias AlterneraWeb.Search.ResultCache
  alias AlterneraWeb.Search.Targets
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.SearchItem
  alias AlterneraWeb.WorkbenchLive
  alias Plug.Conn.Query

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "WB search #{System.unique_integer([:positive])}"})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    [found, other] =
      for path <- ["orders", "parts"] do
        create_http_exchange(tenant, %{
          method: "GET",
          url: "https://wbsearch.example.test/v1/#{path}"
        })
      end

    {:ok,
     conn: log_in_user(conn, admin), tenant: tenant, admin: admin, exchange: found, other: other}
  end

  defp mount_workbench(conn, stored \\ nil) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/monitor?monitor_tab=http",
      "stored" => stored
    })

    view
  end

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  # The nested search in pane `pane`.
  defp search(view, pane \\ 0) do
    Enum.find(live_children(view), &has_element?(&1, "#p#{pane}-search-tab")) ||
      flunk("no search in pane #{pane}")
  end

  defp open_in_workbench_key(page) do
    page
    |> element("#search-open-in-workbench")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-workbench-open")
  end

  # The ids of the rows drawn, in their order.
  defp row_ids(view, prefix) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[id^='#{prefix}']")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, prefix, ""))
  end

  # The rows whose Open reads Shown.
  defp shown_rows(view) do
    ~r/\[data-row-open="([^"]+)"\] \{/
    |> Regex.scan(render(view), capture: :all_but_first)
    |> List.flatten()
  end

  defp open(view, query),
    do: render_hook(view, "open", %{"item" => "search:new?" <> query})

  defp until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("did not happen in time")
      true -> Process.sleep(20) && until(fun, tries - 1)
    end
  end

  defp searched(search, exchange) do
    until(fn ->
      has_element?(search, "#p0-search_results-#{exchange.id}") and
        render(search) =~ "1 result"
    end)
  end

  defp run(search) do
    search |> element("#p0-search-tab-run") |> render_click()
    until(fn -> has_element?(search, "#p0-search-tab-run", "Search again") end)
  end

  defp edit(search, filters) do
    search |> element("#p0-search-tab-filters") |> render_click()
    search |> element("#p0-filter-form") |> render_change(%{"filters" => filters})
  end

  # Another tab selected and the search again: its view is mounted anew.
  defp away_and_back(view, exchange) do
    [key] = tab_keys(view)
    render_hook(view, "open", %{"item" => "exchange:#{exchange.id}"})
    render_hook(view, "select", %{"key" => key})
    search(view)
  end

  describe "in a tab" do
    test "searches nothing until told to, then finds what the filters match",
         %{conn: conn, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60")

      assert has_element?(view, "[data-workbench-tab]", "Search · orders")
      search = search(view)
      assert has_element?(search, "#p0-search-tab-not-searched")
      assert has_element?(search, "#p0-search-tab-summary", "URL: orders")
      assert has_element?(search, "#p0-search-tab-summary", "Last 1 hour")
      refute has_element?(search, "#p0-filter-form")

      search |> element("#p0-search-tab-run") |> render_click()
      searched(search, exchange)
      assert has_element?(search, "#p0-search-tab-run", "Search again")
      refute has_element?(search, "#p0-search-tab-not-searched")

      # A row opens under itself, and as a tab of its own.
      search |> render_hook("toggle_expand", %{"id" => exchange.id})
      assert has_element?(search, "#p0-req-section-#{exchange.id}")
      assert has_element?(search, "[data-row-open='exchange:#{exchange.id}']")
    end

    test "Change filters names the tab after them, and searching hides the form",
         %{conn: conn} do
      view = mount_workbench(conn)
      open(view, "url=orders")
      search = search(view)

      search |> element("#p0-search-tab-filters") |> render_click()

      search
      |> element("#p0-filter-form")
      |> render_change(%{"filters" => %{"url" => "parts", "status" => "200"}})

      until(fn -> has_element?(view, "[data-workbench-tab]", "Search · 200 parts") end)

      search |> element("#p0-filter-form") |> render_submit()
      until(fn -> render(search) =~ "searched" end)
      refute has_element?(search, "#p0-filter-form")
    end

    test "a tab selected again has its rows without a search",
         %{conn: conn, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60")
      search = search(view)
      search |> element("#p0-search-tab-run") |> render_click()
      searched(search, exchange)
      until(fn -> has_element?(search, "#p0-search-tab-run") end)

      [key] = tab_keys(view)
      render_hook(view, "open", %{"item" => "exchange:#{exchange.id}"})
      assert live_children(view) == []

      render_hook(view, "select", %{"key" => key})
      again = search(view)
      assert has_element?(again, "#p0-search_results-#{exchange.id}")
      refute has_element?(again, "#p0-search-tab-not-searched")
    end

    for type <- Enum.map(Targets.all(), & &1.id()),
        mode <- ~w(simple advanced) do
      test "#{type} searches here, #{mode}, with every id under the pane's prefix",
           %{conn: conn} do
        view = mount_workbench(conn)
        open(view, "search_type=#{unquote(type)}&search_tab=#{unquote(mode)}")
        search = search(view)
        search |> element("#p0-search-tab-run") |> render_click()
        until(fn -> has_element?(search, "#p0-search-tab-run", "Search again") end)
        search |> element("#p0-search-tab-filters") |> render_click()

        ids =
          search
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("[id]")
          |> LazyHTML.attribute("id")

        assert Enum.reject(ids, &(&1 =~ ~r/p0-/)) == []
      end
    end

    test "a tab selected again has the rows that were open still open",
         %{conn: conn, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60")
      search = search(view)
      search |> element("#p0-search-tab-run") |> render_click()
      searched(search, exchange)
      until(fn -> has_element?(search, "#p0-search-tab-run") end)
      render_hook(search, "toggle_expand", %{"id" => exchange.id})
      assert has_element?(search, "#p0-req-section-#{exchange.id}")

      [key] = tab_keys(view)
      # A pane or another tab: the view is mounted again either way.
      render_hook(view, "open", %{"item" => "exchange:#{exchange.id}"})
      render_hook(view, "select", %{"key" => key})
      again = search(view)
      until(fn -> has_element?(again, "#p0-req-section-#{exchange.id}") end)

      # Closed again, it stays closed.
      render_hook(again, "toggle_expand", %{"id" => exchange.id})
      render_hook(view, "open", %{"item" => "exchange:#{exchange.id}"})
      render_hook(view, "select", %{"key" => key})
      refute has_element?(search(view), "#p0-req-section-#{exchange.id}")
    end

    test "a row left open comes back in its place, on the page and in a tab",
         %{conn: conn, exchange: exchange, other: other} do
      conn =
        put_connect_params(conn, %{"tab_id" => "wb-order-#{System.unique_integer([:positive])}"})

      {:ok, page, _html} = live(conn, "/search?url=wbsearch&time_range=60")

      until(fn ->
        row_ids(page, "search_results-") == [other.id, exchange.id] and
          not (page |> element("#search-open-in-workbench") |> render() =~ "run=true")
      end)

      # The first row, so that one moved to the end shows.
      render_click(page, "toggle_expand", %{"id" => other.id})
      path = assert_patch(page)
      [key] = open_in_workbench_key(page)

      {:ok, back, _html} = live(conn, path)
      until(fn -> has_element?(back, "#req-section-#{other.id}") end)
      assert row_ids(back, "search_results-") == [other.id, exchange.id]

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => key})
      search = search(view)
      until(fn -> has_element?(search, "#p0-req-section-#{other.id}") end)
      assert row_ids(search, "p0-search_results-") == [other.id, exchange.id]
    end

    test "a sort chosen after the search is there when the tab is selected again",
         %{conn: conn, exchange: exchange, other: other} do
      view = mount_workbench(conn)
      open(view, "url=wbsearch&time_range=60")
      search = search(view)
      run(search)
      assert row_ids(search, "p0-search_results-") == [other.id, exchange.id]

      # orders before parts: the other way round than newest first.
      render_hook(search, "sort", %{"field" => "url", "direction" => "asc"})
      until(fn -> row_ids(search, "p0-search_results-") == [exchange.id, other.id] end)

      again = away_and_back(view, exchange)
      until(fn -> row_ids(again, "p0-search_results-") == [exchange.id, other.id] end)
    end

    test "a sorted page opens as a tab in its order",
         %{conn: conn, exchange: exchange, other: other} do
      {:ok, page, _html} =
        conn
        |> put_connect_params(%{"tab_id" => "wb-sort-#{System.unique_integer([:positive])}"})
        |> live("/search?url=wbsearch&time_range=60")

      until(fn ->
        row_ids(page, "search_results-") == [other.id, exchange.id] and
          not (page |> element("#search-open-in-workbench") |> render() =~ "run=true")
      end)

      render_click(page, "sort", %{"field" => "url", "direction" => "asc"})
      until(fn -> row_ids(page, "search_results-") == [exchange.id, other.id] end)
      [key] = open_in_workbench_key(page)

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => key})
      search = search(view)
      until(fn -> row_ids(search, "p0-search_results-") == [exchange.id, other.id] end)
    end

    test "a grouping and a tree sort chosen after the search are kept",
         %{conn: conn, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=wbsearch&time_range=60&search_view=tree&search_group_by=host")
      search = search(view)
      run(search)
      render_hook(search, "add_group_key", %{"key" => "method"})
      render_hook(search, "set_tree_sort", %{"sort" => "url"})
      assert has_element?(search, "#p0-search-remove-group-key-method")

      again = away_and_back(view, exchange)
      assert has_element?(again, "#p0-search-remove-group-key-host")
      assert has_element?(again, "#p0-search-remove-group-key-method")
      assert has_element?(again, "#p0-search-tree-sort-form option[value=url][selected]")
    end

    test "filters edited and not searched leave the rows there",
         %{conn: conn, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60")
      search = search(view)
      run(search)
      edit(search, %{"url" => "", "status" => "404", "time_range" => "60"})
      assert has_element?(search, "#p0-search_results-#{exchange.id}")

      again = away_and_back(view, exchange)
      assert has_element?(again, "#p0-search_results-#{exchange.id}")
      assert has_element?(again, "#p0-search-tab-summary", "Status: 404")
      # Cleared, it stays cleared.
      refute has_element?(again, "#p0-search-tab-summary", "URL")

      # What is searched next is what the filters say.
      again |> element("#p0-search-tab-run") |> render_click()
      until(fn -> not has_element?(again, "#p0-search_results-#{exchange.id}") end)
    end

    test "rows of an earlier search do not come back under a later one's filters",
         %{conn: conn, admin: admin, tenant: tenant, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60")
      search = search(view)
      run(search)
      ["search:" <> id] = tab_keys(view)
      edit(search, %{"url" => "parts", "time_range" => "60"})
      # The next search began, and was cancelled before it had rows to keep.
      admin |> ResultCache.key(tenant.id, id) |> ResultCache.supersede("http")

      again = away_and_back(view, exchange)
      assert has_element?(again, "#p0-search-tab-not-searched")
    end

    test "a dialog of the search has Escape to itself", %{conn: conn} do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60")
      search = search(view)
      run(search)
      escape = "#workbench-modal[phx-window-keydown=minimise]"
      assert has_element?(view, escape)

      search |> element("button", "Columns") |> render_click()
      assert has_element?(search, "#p0-search-columns-modal")
      until(fn -> not has_element?(view, escape) end)
      # The frame keeps its own close button meanwhile.
      assert has_element?(view, "#workbench-modal-close-x")

      search |> element("#p0-search-columns-modal") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(search, "#p0-search-columns-modal")
      until(fn -> has_element?(view, escape) end)
    end

    test "a masked body is shown in the tab's own row", %{conn: conn, tenant: tenant} do
      # A pattern every tenant masks bodies by.
      body = ~s({"password": "wb-sekrit"})

      masked =
        create_http_exchange(tenant, %{
          url: "https://wbsearch.example.test/v1/pay",
          response_storage_type: :inline_text,
          response_text_body: body,
          response_body_size: byte_size(body),
          response_content_type: "application/json"
        })

      view = mount_workbench(conn)
      open(view, "url=pay&time_range=60")
      search = search(view)
      run(search)
      render_hook(search, "toggle_expand", %{"id" => masked.id})
      assert has_element?(search, "#p0-body-response-#{masked.id}")
      refute render(search) =~ "wb-sekrit"

      ref = MaskingFixtures.ref("http", masked, "response_body")
      render_hook(search, "reveal_masked_value", %{"row" => ref})

      assert_push_event(search, "update_body_display", %{"swap_content" => true} = shown)
      assert shown["body_id"] == "p0-body-response-#{masked.id}"
      assert shown["content"] =~ "wb-sekrit"
    end

    test "a tree opened again has its groups and rows still open",
         %{conn: conn, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=wbsearch&time_range=60&search_view=tree&search_group_by=host")
      search = search(view)
      search |> element("#p0-search-tab-run") |> render_click()
      until(fn -> has_element?(search, "[data-tree-node='group']") end)
      until(fn -> has_element?(search, "#p0-search-tab-run") end)
      search |> element("[data-tree-node='group']") |> render_click()
      search |> element("#p0-search-tree-exchange-#{exchange.id}") |> render_click()
      details = "#p0-search-tree-exchange-details-#{exchange.id}"
      until(fn -> has_element?(search, details) end)

      [key] = tab_keys(view)
      render_hook(view, "open", %{"item" => "exchange:#{exchange.id}"})
      render_hook(view, "select", %{"key" => key})
      again = search(view)
      until(fn -> has_element?(again, details) end)
    end

    test "a row in tree view has Open too", %{conn: conn, exchange: exchange} do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60&search_view=tree&search_group_by=none")
      search = search(view)
      search |> element("#p0-search-tab-run") |> render_click()

      until(fn ->
        has_element?(search, "#p0-search-tree-exchange-#{exchange.id}") and
          has_element?(search, "[data-row-open='exchange:#{exchange.id}']")
      end)
    end

    test "the connection of a row moves the page behind and minimises the Workbench",
         %{conn: conn} do
      view = mount_workbench(conn)
      open(view, "url=orders")
      search = search(view)

      render_hook(search, "show_connection", %{
        "connection-id" => Ecto.UUID.generate(),
        "type" => "inbound"
      })

      assert_push_event(search, "workbench:navigate", %{href: "/monitor?" <> _query})
      until(fn -> live_children(view) == [] end)
    end

    test "closing the tab forgets its rows", %{conn: conn, exchange: exchange} = ctx do
      view = mount_workbench(conn)
      open(view, "url=orders&time_range=60")
      search = search(view)
      search |> element("#p0-search-tab-run") |> render_click()
      searched(search, exchange)
      until(fn -> has_element?(search, "#p0-search-tab-run") end)

      ["search:" <> id = key] = tab_keys(view)
      cache_key = ResultCache.key(ctx.admin, ctx.tenant.id, id)
      assert %{snapshots: %{"http" => _rows}} = ResultCache.fetch(cache_key)

      render_hook(view, "close", %{"key" => key})
      until(fn -> not match?(%{snapshots: %{"http" => _}}, ResultCache.fetch(cache_key)) end)
    end

    test "Show on Search page moves the page behind", %{conn: conn, tenant: tenant} do
      view = mount_workbench(conn)
      open(view, "url=orders&methods[]=GET&methods[]=POST")
      view |> element("#workbench-search-show-on-page") |> render_click()

      assert_push_event(view, "workbench:navigate", %{href: "/search?" <> query})
      params = Query.decode(query)
      assert %{"url" => "orders", "methods" => ["GET", "POST"]} = params
      assert params["tenant_id"] == tenant.id
    end
  end

  describe "in a split" do
    test "a row opens in the other pane, and says it is shown",
         %{conn: conn, exchange: exchange, other: other} do
      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => "exchange:#{exchange.id}"})
      open(view, "url=orders")
      # The search goes to the second pane, which has the focus.
      render_hook(view, "split", %{"orientation" => "right"})
      assert has_element?(view, "#p1-search-tab")
      assert shown_rows(view) == ["exchange:#{exchange.id}"]

      render_hook(view, "open", %{"item" => "exchange:#{other.id}"})
      assert has_element?(view, "#p1-search-tab")
      assert shown_rows(view) == ["exchange:#{other.id}"]
    end
  end

  describe "kept" do
    test "a reload keeps the filters, not the rows", %{conn: conn, tenant: tenant} do
      stored = %{
        "items" => [
          %{
            "key" => "search:new?url=orders&status=5xx",
            "tenant_id" => tenant.id,
            "pane" => 0
          }
        ],
        "selected" => nil
      }

      view = mount_workbench(conn, stored)
      assert has_element?(view, "[data-workbench-tab]", "Search · 5xx orders")
      assert has_element?(search(view), "#p0-search-tab-not-searched", "Not searched yet")
    end

    test "a reload selects the search tab again, in its pane",
         %{conn: conn, tenant: tenant, exchange: exchange, other: other} do
      id = Ecto.UUID.generate()

      stored = fn layout ->
        Map.merge(
          %{
            "items" =>
              for {key, pane} <- [
                    {"exchange:#{exchange.id}", 0},
                    {"exchange:#{other.id}", layout["focused"]},
                    {"search:new?as=#{id}&url=orders", layout["focused"]}
                  ] do
                %{"key" => key, "tenant_id" => tenant.id, "pane" => pane}
              end,
            "selected" => "search:" <> id
          },
          layout
        )
      end

      view = mount_workbench(conn, stored.(%{"focused" => 0}))
      assert has_element?(view, "[data-workbench-tab='search:#{id}'][data-selected=true]")
      assert has_element?(search(view), "#p0-search-tab-not-searched")

      split = %{
        "focused" => 1,
        "layout" => %{"split" => "right", "ratio" => 0.5, "children" => [0, 1]},
        "pane_selected" => ["exchange:#{exchange.id}", "search:" <> id]
      }

      view = mount_workbench(conn, stored.(split))
      assert has_element?(search(view, 1), "#p1-search-tab-not-searched")
    end

    test "the key a reload asks for has the query and the tab's id", %{
      admin: admin,
      tenant: tenant
    } do
      ctx = %{current_user: admin, tenant_id: tenant.id}

      {:ok, {SearchItem, id}} =
        Workbench.parse_key("search:new?from=tab-1&url=orders&tenant_id=x")

      assert {:ok, state} = SearchItem.load(id, ctx)
      assert SearchItem.key(state) == "search:" <> state.id
      stored = SearchItem.storage_key(state)
      assert stored == "search:new?as=#{state.id}&url=orders"

      {:ok, {SearchItem, id}} = Workbench.parse_key(stored)
      assert {:ok, again} = SearchItem.load(id, ctx)
      assert Map.take(again, [:id, :query]) == Map.take(state, [:id, :query])
      assert Workbench.item_path(stored, tenant.id) =~ ~r{^/search\?url=orders&tenant_id=}
    end
  end

  describe "from the Search page" do
    test "Open in Workbench brings the rows found", %{conn: conn, exchange: exchange} do
      tab_id = "wb-search-#{System.unique_integer([:positive])}"

      {:ok, page, _html} =
        conn
        |> put_connect_params(%{"tab_id" => tab_id})
        |> live("/search?url=orders&time_range=60")

      until(fn ->
        has_element?(page, "#search_results-#{exchange.id}") and
          not (page |> element("#search-open-in-workbench") |> render() =~ "run=true")
      end)

      [key] = open_in_workbench_key(page)

      assert key =~ "from=#{tab_id}"

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => key})
      search = search(view)
      assert has_element?(search, "#p0-search_results-#{exchange.id}")
      assert has_element?(search, "#p0-search-tab-status", "1 result")
    end

    test "Open in Workbench keeps the rows open on the page open",
         %{conn: conn, exchange: exchange} do
      {:ok, page, _html} =
        conn
        |> put_connect_params(%{"tab_id" => "wb-open-#{System.unique_integer([:positive])}"})
        |> live("/search?url=orders&time_range=60")

      until(fn ->
        has_element?(page, "#search_results-#{exchange.id}") and
          not (page |> element("#search-open-in-workbench") |> render() =~ "run=true")
      end)

      render_click(page, "toggle_expand", %{"id" => exchange.id})
      [key] = open_in_workbench_key(page)

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => key})
      search = search(view)
      until(fn -> has_element?(search, "#p0-req-section-#{exchange.id}") end)
    end

    test "without a Workbench a search is its page", %{tenant: tenant} do
      assert Workbench.item_path("search:new?from=t&methods[]=GET&methods[]=POST", tenant.id) ==
               "/search?" <>
                 URI.encode_query([
                   {"methods[]", "GET"},
                   {"methods[]", "POST"},
                   {"tenant_id", tenant.id}
                 ])
    end
  end
end
