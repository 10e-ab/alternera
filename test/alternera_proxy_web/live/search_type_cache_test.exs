defmodule AlterneraProxyWeb.SearchTypeCacheTest do
  @moduledoc """
  The per-type results cache on the Search page: a type switched away from
  keeps its settled results in the LiveView, a switch back restores them
  without a query, the chart is redrawn from the buckets it was drawn from,
  and a graph switch replays held buckets instead of re-running the stats.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.ScopedEnv

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-cache-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, user: user, tenant: tenant}
  end

  test "switching back restores the results and the chart without a search", ctx do
    one = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://cache.example.test/one"})
    two = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://cache.example.test/two"})

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), "/search?url=cache.example.test")
    assert_row_rendered(view, one.id)
    assert_row_rendered(view, two.id)
    settled = wait_until(view, &settled?/1)
    assert settled.timeline_has_data
    assert settled.timeline_buckets["requests"].complete
    assert settled.type_cache == %{}

    render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
    assert_patch(view)

    away = assigns(view)
    assert away.search_type == "websocket_messages"
    assert away.displayed_count == 0
    assert %{"http" => snapshot} = away.type_cache
    assert snapshot.rows == 2
    assert snapshot.assigns.filters["url"] == "cache.example.test"

    render_click(view, "switch_search_type", %{"tab" => "http"})
    back_path = assert_patch(view)
    assert back_path =~ "url=cache.example.test"
    refute back_path =~ "search_type="

    back = assigns(view)
    assert back.search_type == "http"
    assert back.type_cache == %{}
    # Nothing was queried: no task, no ref, the same rows, the same count.
    refute back.search_loading
    assert back.search_ref == nil
    assert back.search_task_pid == nil
    assert length(back.accumulated_results) == 2
    assert back.displayed_count == 2
    assert back.total_count == settled.total_count
    assert back.filters["url"] == "cache.example.test"
    assert back.active_filter_count == 1
    assert_row_rendered(view, one.id)
    assert_row_rendered(view, two.id)

    # The chart came back from the held buckets, in one replace batch.
    assert back.timeline_has_data
    refute back.timeline_loading
    assert back.timeline_started_at == nil
    assert_push_event(view, "timeline:init", %{graph_type: "requests"})

    assert_push_event(view, "timeline:data", %{
      graph_type: "requests",
      mode: "replace",
      has_more: false
    })
  end

  test "the kept time range sits above the restored results", ctx do
    ex = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://range.example.test/one"})

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), "/search?url=range.example.test&time_range=1440")

    assert_row_rendered(view, ex.id)
    wait_until(view, &settled?/1)

    render_click(view, "switch_search_type", %{"tab" => "ssl_errors"})
    assert_patch(view)

    # A range chosen on the other type is what a switch keeps.
    render_change(view, "update_filters", %{
      "filters" => %{"time_range" => "60", "host" => "", "message" => ""}
    })

    assert_patch(view)

    render_click(view, "switch_search_type", %{"tab" => "http"})
    back_path = assert_patch(view)
    assert back_path =~ "time_range=60"
    assert back_path =~ "url=range.example.test"

    back = assigns(view)
    assert back.filters["time_range"] == "60"
    assert back.filters["url"] == "range.example.test"
    assert length(back.accumulated_results) == 1
    assert_row_rendered(view, ex.id)
  end

  test "a search still running is not cached, so the type comes back empty", ctx do
    ex =
      ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://inflight.example.test/one"})

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), "/search?url=inflight.example.test")

    assert_row_rendered(view, ex.id)
    wait_until(view, &settled?/1)
    put_assigns(view, %{search_loading: true})

    render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
    assert_patch(view)
    assert assigns(view).type_cache == %{}

    render_click(view, "switch_search_type", %{"tab" => "http"})
    back_path = assert_patch(view)
    refute back_path =~ "url="

    back = assigns(view)
    assert back.filters["url"] == ""
    assert back.accumulated_results == []
    assert back.displayed_count == 0
  end

  test "a graph switch replays held buckets instead of re-running the stats", ctx do
    ex = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://graph.example.test/one"})

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), "/search?url=graph.example.test")
    assert_row_rendered(view, ex.id)
    wait_until(view, &settled?/1)

    # The first look at another graph queries it.
    render_click(view, "switch_timeline_graph", %{"graph" => "status_codes"})
    assert_patch(view)
    after_switch = wait_until(view, &settled?/1)
    assert is_integer(after_switch.timeline_elapsed_ms)
    assert after_switch.timeline_buckets["status_codes"].complete
    assert after_switch.timeline_buckets["requests"].complete

    # Going back is a redraw: no task started, the chart gets its buckets at once.
    render_click(view, "switch_timeline_graph", %{"graph" => "requests"})
    assert_patch(view)

    back = assigns(view)
    assert back.timeline_graph == "requests"
    refute back.timeline_loading
    assert back.timeline_task_pid == nil
    assert back.timeline_started_at == nil
    assert back.timeline_load_ref == after_switch.timeline_load_ref
    assert back.timeline_elapsed_ms == after_switch.timeline_elapsed_ms
    assert_push_event(view, "timeline:init", %{graph_type: "requests"})

    assert_push_event(view, "timeline:data", %{
      graph_type: "requests",
      mode: "replace",
      has_more: false
    })
  end

  test "a new search drops the held buckets", ctx do
    ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://fresh.example.test/one"})

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), "/search?url=fresh.example.test")
    wait_until(view, &settled?/1)
    assert assigns(view).timeline_buckets["requests"].complete

    render_click(view, "search", %{})
    # The buckets are cleared the moment the search starts; the stats then
    # rebuild them.
    rebuilt = wait_until(view, &settled?/1)
    assert rebuilt.timeline_buckets["requests"].complete
    assert rebuilt.timeline_load_ref != nil
  end

  test "the cap drops the oldest snapshot", ctx do
    defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    ScopedEnv.put_test_override(
      :proxy_defaults,
      Keyword.put(defaults, :search_type_cache_max_rows, 1)
    )

    ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://cap.example.test/one"})

    session =
      ListFixtures.create_ws_session(ctx.tenant, %{upstream_url: "wss://cap.example.test/chat"})

    ListFixtures.create_ws_message(ctx.tenant, session, %{payload_text: "cap-payload"})

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), "/search?url=cap.example.test")
    wait_until(view, &settled?/1)

    render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
    assert_patch(view)
    assert Map.keys(assigns(view).type_cache) == ["http"]

    render_change(view, "update_filters", %{"filters" => %{"payload" => "cap-payload"}})
    assert_patch(view)
    render_click(view, "search", %{})
    wait_until(view, &settled?/1)
    assert length(assigns(view).accumulated_results) == 1

    # Two snapshots hold two rows, one over the cap: the older one goes.
    render_click(view, "switch_search_type", %{"tab" => "ssl_errors"})
    assert_patch(view)
    assert Map.keys(assigns(view).type_cache) == ["websocket_messages"]
  end

  # The tenant switcher is a live navigation to the same route, so the
  # LiveView keeps its process and only re-runs handle_params: a snapshot
  # held for another type must not survive into the next tenant.
  test "a tenant switch drops the held snapshots", ctx do
    other = create_tenant()
    create_membership(ctx.user, other)
    ex = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://tenant-a.example.test/x"})

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), "/search?url=tenant-a.example.test")

    assert_row_rendered(view, ex.id)
    wait_until(view, &settled?/1)

    render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
    assert_patch(view)
    assert %{"http" => _} = assigns(view).type_cache

    render_patch(view, "/search?search_type=websocket_messages&tenant_id=#{other.id}")

    switched = assigns(view)
    assert switched.current_tenant_id == other.id
    assert switched.type_cache == %{}

    render_click(view, "switch_search_type", %{"tab" => "http"})
    assert_patch(view)
    wait_until(view, &settled?/1)

    refute render(view) =~ ~s(data-row-id="#{ex.id}")
    assert assigns(view).accumulated_results == []
  end

  # -- Helpers --

  defp settled?(assigns) do
    not assigns.search_loading and assigns.timeline_pending_request == nil and
      not assigns.timeline_loading
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp put_assigns(view, new_assigns) do
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      %{state | socket: %{socket | assigns: Map.merge(socket.assigns, new_assigns)}}
    end)
  end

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
