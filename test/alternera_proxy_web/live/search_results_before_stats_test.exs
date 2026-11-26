defmodule AlterneraProxyWeb.SearchResultsBeforeStatsTest do
  @moduledoc """
  The /search page delivers the results table before it computes the
  timeline/stats, and shows how long each part took.

  Before this, a new search kicked off the timeline's per-bucket COUNT
  queries (same ILIKE filters as the search) at the same moment as the
  results query, so the two competed for the 3-connection SearchRepo pool
  and the table stayed stale until everything had finished. Now the
  timeline is parked (`timeline_pending_request`) until a page of results
  has been delivered, and is never run at all when the search is empty.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-order-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "results before stats" do
    test "a text-filter search parks the timeline until the table is populated", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://order.example.test/first"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=order.example.test")

      # A search in flight has the timeline prepared but not started. Against a
      # one-row fixture the search can already be done by the time we look, so
      # this snapshot only asserts when it caught the search running — the
      # end-state assertions below hold either way.
      assigns = assigns(view)

      if assigns.search_loading do
        assert assigns.timeline_loading
        assert assigns.timeline_pending_request != nil
        assert assigns.timeline_started_at == nil
        assert assigns.timeline_timeout_ref == nil
      end

      assert_row_rendered(view, ex.id)

      # Once the page is on screen the parked timeline runs to completion.
      assigns =
        wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      assert is_integer(assigns.search_elapsed_ms)
      assert is_integer(assigns.timeline_elapsed_ms)
    end

    test "collapsing while the timeline is parked drops it", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://collapse.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=collapse.example.test")
      assert_row_rendered(view, ex.id)
      wait_until(view, &(not &1.search_loading))

      # Collapse can land while a search still has the timeline parked. Racing a
      # real search for that window is not reproducible, so the parked state is
      # installed directly: what matters is that collapsing drops it, leaving
      # start_pending_timeline/1 with nothing to fire when results arrive.
      put_assigns(view, %{
        timeline_pending_request: %{load_ref: assigns(view).timeline_load_ref},
        timeline_loading: true
      })

      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      assigns = assigns(view)
      assert assigns.timeline_collapsed
      assert assigns.timeline_pending_request == nil
      assert assigns.timeline_started_at == nil
      refute assigns.timeline_loading
    end

    test "expanding mid-search defers too, expanding after it does not", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://expand.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=expand.example.test&timeline_collapsed=true")
      assert_row_rendered(view, ex.id)
      wait_until(view, &(not &1.search_loading))

      # A search still in flight has no results on screen yet, so an expand must
      # park like a new search does instead of racing the results query.
      put_assigns(view, %{search_loading: true})
      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      assigns = assigns(view)
      assert assigns.timeline_pending_request != nil
      assert assigns.timeline_started_at == nil

      # Collapse, clear the in-flight flag, expand again: with the results
      # already delivered there is nothing to wait for.
      render_click(view, "toggle_timeline", %{})
      assert_patch(view)
      put_assigns(view, %{search_loading: false, timeline_elapsed_ms: nil})
      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      # The load started at once; with one exchange it may already have
      # finished, which clears the start and records the elapsed time.
      assigns = assigns(view)
      assert assigns.timeline_pending_request == nil

      assert is_integer(assigns.timeline_started_at) or
               is_integer(assigns.timeline_elapsed_ms)
    end

    test "switching the graph type mid-search defers too", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://graph.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=graph.example.test")
      assert_row_rendered(view, ex.id)
      wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      put_assigns(view, %{search_loading: true})
      render_click(view, "switch_timeline_graph", %{"graph" => "status_codes"})
      assert_patch(view)

      assigns = assigns(view)
      assert assigns.timeline_graph == "status_codes"
      assert assigns.timeline_pending_request != nil
      assert assigns.timeline_started_at == nil
    end

    test "an empty search never runs the timeline", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=nothing-matches.example.test")

      assigns = wait_until(view, &(not &1.search_loading and not &1.timeline_loading))

      assert assigns.total_count == 0
      assert assigns.timeline_pending_request == nil
      # Never started: no start stamp and no elapsed figure.
      assert assigns.timeline_started_at == nil
      assert assigns.timeline_elapsed_ms == nil
      assert is_integer(assigns.search_elapsed_ms)
    end
  end

  describe "timing badge" do
    test "shows search and stats durations after a search", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://timing.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=timing.example.test")
      assert_row_rendered(view, ex.id)
      wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      assert has_element?(view, "#simple-search-timing")
      text = element_text(view, "#simple-search-timing")
      assert text =~ ~r/search \d+(\.\d+)?(ms|s)/
      assert text =~ ~r/stats \d+(\.\d+)?(ms|s)/
    end

    test "drops the stats duration when the next search runs no timeline", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://stale.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=stale.example.test")
      assert_row_rendered(view, ex.id)

      assigns =
        wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      assert is_integer(assigns.timeline_elapsed_ms)

      # Collapsed timeline ⇒ the new search clears it instead of loading it;
      # the previous search's "stats Ns" must not survive into this one.
      render_click(view, "toggle_timeline", %{})
      assert_patch(view)
      render_click(view, "search", %{})
      assert_patch(view)

      assigns = wait_until(view, &(not &1.search_loading))
      assert assigns.timeline_elapsed_ms == nil
      refute element_text(view, "#simple-search-timing") =~ "stats"
    end

    test "drops the search duration when the query fails to build", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://invalid.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=invalid.example.test")
      assert_row_rendered(view, ex.id)
      assigns = wait_until(view, &(not &1.search_loading))
      assert is_integer(assigns.search_elapsed_ms)

      # An unsupported combinator makes QueryBuilder refuse the structure, so no
      # search runs at all — the previous run's duration must not linger.
      put_assigns(view, %{
        search_mode: "advanced",
        query_structure: %{"combinator" => "xor", "conditions" => [], "groups" => []}
      })

      render_click(view, "search", %{})

      assigns = assigns(view)
      assert assigns.error_message == "Search query is invalid"
      assert assigns.search_elapsed_ms == nil
      assert assigns.search_started_at == nil
    end

    test "keeps a finished stats duration when the chart is collapsed", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://keep.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=keep.example.test")
      assert_row_rendered(view, ex.id)

      assigns =
        wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      assert is_integer(assigns.timeline_elapsed_ms)
      total_count = assigns.total_count

      # Collapsing hides the chart, not the record of what this search cost.
      # The count the timeline produced stays on screen, so its duration stays
      # with it — the stale case is a NEW search, cleared by clear_timeline_data.
      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      assigns = assigns(view)
      assert assigns.timeline_collapsed
      assert assigns.total_count == total_count
      assert assigns.timeline_elapsed_ms != nil
      assert element_text(view, "#simple-search-timing") =~ "stats"
    end

    test "cancelling records what the run cost up to the click", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://cancel.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=cancel.example.test")
      assert_row_rendered(view, ex.id)
      wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      # Cancel is an exit path like any other: it must stamp the elapsed time
      # rather than leave the badge on the last chunk's figure.
      put_assigns(view, %{
        search_loading: true,
        search_started_at: System.monotonic_time(:millisecond) - 4_000,
        search_elapsed_ms: 12
      })

      render_click(view, "cancel_search", %{})

      assigns = assigns(view)
      refute assigns.search_loading
      assert assigns.search_started_at == nil
      assert assigns.search_elapsed_ms >= 4_000
    end

    test "a timed-out search still reports how long it ran", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://timeout.example.test/one"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=timeout.example.test")
      assert_row_rendered(view, ex.id)
      wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      # Stand in for a search that has been running past the watchdog: on a
      # standard search search_elapsed_ms is nil until it finishes, so clearing
      # the start without stamping would take the whole badge off screen.
      ref = make_ref()

      put_assigns(view, %{
        search_ref: ref,
        search_task_pid: nil,
        search_loading: true,
        search_started_at: System.monotonic_time(:millisecond) - 3_000,
        search_elapsed_ms: nil
      })

      send(view.pid, {:search_timeout, ref})
      render(view)

      assigns = assigns(view)
      refute assigns.search_loading
      assert assigns.search_started_at == nil
      assert assigns.search_elapsed_ms >= 3_000
      assert element_text(view, "#simple-search-timing") =~ "search"
    end

    test "is absent before any search has run", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      refute has_element?(view, "#simple-search-timing")
    end
  end

  describe "format_elapsed/1" do
    import AlterneraProxyWeb.Components.SearchTiming, only: [format_elapsed: 1]

    test "picks a unit by magnitude" do
      assert format_elapsed(850) == "850ms"
      assert format_elapsed(1_230) == "1.23s"
      # Exact seconds keep both decimals so the live badge does not jitter.
      assert format_elapsed(5_000) == "5.00s"
      assert format_elapsed(65_000) == "1m 05s"
      assert format_elapsed(nil) == ""
    end
  end

  # -- Helpers --

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # Forces assigns that have no UI path in this test (an advanced query the
  # builder refuses can't be entered through the query-builder form).
  defp put_assigns(view, new_assigns) do
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      %{state | socket: %{socket | assigns: Map.merge(socket.assigns, new_assigns)}}
    end)
  end

  # The search and timeline run in Tasks; poll the LiveView's state until
  # `pred` holds and return the assigns that satisfied it.
  # 20ms x tries. The old 100-try (2s) budget was tight enough to flake on CI,
  # where a loaded runner and a busy connection pool can leave the timeline
  # query outstanding for several seconds — the test then reported
  # `timeline_loading: true` for work that was simply still running. A passing
  # run is unaffected: this returns the moment the predicate holds.
  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) ->
        assigns

      tries == 0 ->
        flunk(
          "condition never held; last assigns: #{inspect(Map.take(assigns, [:search_loading, :timeline_loading, :timeline_pending_request, :total_count]))}"
        )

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

  defp element_text(view, selector) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(selector)
    |> Floki.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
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

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(default_attrs, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
