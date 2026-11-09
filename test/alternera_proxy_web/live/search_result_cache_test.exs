defmodule AlterneraProxyWeb.SearchResultCacheLiveTest do
  @moduledoc """
  The Search page across a trip away and back: a settled search is written
  to `ResultCache` under the browser tab id the socket connects with, and a
  new mount of the page in the same tab restores it without a query.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxyWeb.Search.ResultCache

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-rcache-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    tab = "tab-#{System.unique_integer([:positive])}"
    {:ok, user: user, tenant: tenant, tab: tab}
  end

  test "a bare URL reopens the last type with its results and chart, without a query", ctx do
    one = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://back.example.test/one"})
    two = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://back.example.test/two"})

    conn = in_tab(ctx)
    {:ok, view, _html} = live(conn, "/search?url=back.example.test&time_range=1440")
    assert_row_rendered(view, one.id)
    first = wait_until(view, &settled?/1)
    assert first.result_cache_key != nil

    assert %{snapshots: %{"http" => written}, last_type: "http"} =
             ResultCache.fetch(first.result_cache_key)

    assert written.rows == 2
    assert written.assigns.total_count == first.total_count
    assert written.assigns.timeline_buckets["requests"].complete

    # Leave the page: a new mount in the same browser tab, on a bare URL.
    # The page rewrites its URL to the snapshot's during the mount's own
    # handle_params pass, so the patch is part of the join rather than an
    # event the test sees; the page's own URI is what it reads afterwards.
    {:ok, back_view, _html} = live(conn, "/search")
    back = assigns(back_view)
    assert back.current_uri =~ "url=back.example.test"
    assert back.current_uri =~ "time_range=1440"
    assert back.search_type == "http"
    assert back.filters["url"] == "back.example.test"
    assert back.filters["time_range"] == "1440"
    assert length(back.accumulated_results) == 2
    assert back.displayed_count == 2
    assert back.total_count == first.total_count
    refute back.search_loading
    assert back.search_ref == nil
    assert back.type_cache == %{}
    assert_row_rendered(back_view, one.id)
    assert_row_rendered(back_view, two.id)
    assert back.timeline_has_data
    assert_push_event(back_view, "timeline:data", %{graph_type: "requests", mode: "replace"})
  end

  test "another browser tab, or a tab the reload replaced, gets nothing", ctx do
    ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://tabs.example.test/one"})

    conn = in_tab(ctx)
    {:ok, view, _html} = live(conn, "/search?url=tabs.example.test")
    first = wait_until(view, &settled?/1)
    assert map_size(ResultCache.fetch(first.result_cache_key).snapshots) == 1

    other = log_in_user(ctx.conn, ctx.user) |> put_connect_params(%{"tab_id" => "other-tab"})
    {:ok, other_view, _html} = live(other, "/search")
    assert assigns(other_view).accumulated_results == []
    refute assigns(other_view).current_uri =~ "url="

    # A reload sends the old id along, and what it held goes.
    reloaded =
      log_in_user(ctx.conn, ctx.user)
      |> put_connect_params(%{"tab_id" => "fresh-tab", "replaced_tab_id" => ctx.tab})

    {:ok, reloaded_view, _html} = live(reloaded, "/search")
    assert assigns(reloaded_view).accumulated_results == []
    refute assigns(reloaded_view).current_uri =~ "url="
    assert ResultCache.fetch(first.result_cache_key).snapshots == %{}
  end

  test "a URL with other filters runs its own search instead of the snapshot", ctx do
    kept = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://kept.example.test/one"})

    other =
      ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://other.example.test/one"})

    conn = in_tab(ctx)
    {:ok, view, _html} = live(conn, "/search?url=kept.example.test")
    assert_row_rendered(view, kept.id)
    wait_until(view, &settled?/1)

    {:ok, back_view, _html} = live(conn, "/search?url=other.example.test")
    assert_row_rendered(back_view, other.id)
    back = wait_until(back_view, &settled?/1)
    assert back.filters["url"] == "other.example.test"
    refute render(back_view) =~ "data-row-id=\"#{kept.id}\""
  end

  test "the same URL as the snapshot restores it, as a back navigation does", ctx do
    ex = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://same.example.test/one"})

    conn = in_tab(ctx)
    {:ok, view, _html} = live(conn, "/search?url=same.example.test&time_range=1440")
    assert_row_rendered(view, ex.id)
    first = wait_until(view, &settled?/1)

    {:ok, back_view, _html} = live(conn, "/search?url=same.example.test&time_range=1440")
    back = assigns(back_view)
    refute back.search_loading
    assert back.search_ref == nil
    assert length(back.accumulated_results) == 1
    assert back.total_count == first.total_count
    assert_row_rendered(back_view, ex.id)
  end

  test "a link to another graph of the cached search draws that graph", ctx do
    ex = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://graph.example.test/one"})

    conn = in_tab(ctx)
    {:ok, view, _html} = live(conn, "/search?url=graph.example.test&time_range=1440")
    assert_row_rendered(view, ex.id)
    wait_until(view, &settled?/1)

    # The snapshot was on Requests; the restore draws it, and the URL's graph
    # must then replace it rather than leave Requests' bars under its tab.
    {:ok, back_view, _html} =
      live(conn, "/search?url=graph.example.test&time_range=1440&timeline_graph=response_time")

    assert_push_event(back_view, "timeline:init", %{graph_type: "response_time"})
    back = wait_until(back_view, &settled?/1)
    assert back.timeline_graph == "response_time"
    assert back.search_ref == nil
    assert back.timeline_buckets["response_time"].complete
  end

  test "every searched type comes back: the last one on screen, the others in the strip", ctx do
    ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://multi.example.test/one"})

    session =
      ListFixtures.create_ws_session(ctx.tenant, %{upstream_url: "wss://multi.example.test/chat"})

    ListFixtures.create_ws_message(ctx.tenant, session, %{payload_text: "multi-payload"})

    conn = in_tab(ctx)
    {:ok, view, _html} = live(conn, "/search?url=multi.example.test")
    wait_until(view, &settled?/1)

    render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
    assert_patch(view)
    render_change(view, "update_filters", %{"filters" => %{"payload" => "multi-payload"}})
    assert_patch(view)
    render_click(view, "search", %{})
    ws = wait_until(view, &settled?/1)
    assert length(ws.accumulated_results) == 1

    {:ok, back_view, _html} = live(conn, "/search")
    back = assigns(back_view)
    assert back.current_uri =~ "search_type=websocket_messages"
    assert back.current_uri =~ "payload=multi-payload"
    assert back.search_type == "websocket_messages"
    assert length(back.accumulated_results) == 1
    assert Map.keys(back.type_cache) == ["http"]
    assert back.type_cache["http"].rows == 1

    # The strip switch back to HTTP is served from the in-process cache.
    render_click(back_view, "switch_search_type", %{"tab" => "http"})
    assert_patch(back_view)
    http = assigns(back_view)
    assert http.filters["url"] == "multi.example.test"
    assert length(http.accumulated_results) == 1
    refute http.search_loading
  end

  test "a search that never settled writes nothing, and no tab id means no cache", ctx do
    ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://notab.example.test/one"})

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), "/search?url=notab.example.test")
    settled = wait_until(view, &settled?/1)
    assert settled.result_cache_key == nil
    assert settled.browser_tab_id == nil
  end

  # -- Helpers --

  defp in_tab(ctx),
    do: ctx.conn |> log_in_user(ctx.user) |> put_connect_params(%{"tab_id" => ctx.tab})

  defp settled?(assigns) do
    not assigns.search_loading and assigns.timeline_pending_request == nil and
      not assigns.timeline_loading
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) ->
        assigns

      tries == 0 ->
        flunk("condition never held; last assigns: search_loading=#{assigns.search_loading}")

      true ->
        Process.sleep(20)
        wait_until(view, pred, tries - 1)
    end
  end

  defp assert_row_rendered(view, exchange_id, tries \\ 200) do
    if render(view) =~ "data-row-id=\"#{exchange_id}\"" do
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
end
