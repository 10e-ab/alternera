defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabLiveFilterTest do
  @moduledoc """
  Filters must apply to LIVE (broadcast) exchanges, not just to the database
  query that populates the table.

  Real-time matching uses the precomputed `:filters_lowercase` assign, while
  the visible filter state lives in `:filters`. Every path that sets one must
  set the other; when they drift, broadcast exchanges bypass the filter
  entirely (or, after a clear, stay hidden). `HttpTabFiltersTest` covers the
  predicate itself — these tests cover the wiring, which is where the bug has
  repeatedly been.

  Live exchanges are injected the way the proxy delivers them: a
  `{:stream_batch, :http_exchanges, batch}` message to the monitor LiveView.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.ProxyMonitor.HttpTab

  @matching_url "https://erp.local:443/translate-sapi/v1/ping"
  @other_url "https://eu1.ingest.example.com:8443/api/v2/metrics"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Live Filter User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  # Mirrors what the recorder broadcasts through StreamBuffer for a completed
  # exchange, and what ProxyMonitorLive forwards to the HTTP tab.
  defp broadcast_exchange(view, url, overrides \\ %{}) do
    exchange =
      Map.merge(
        %{
          # UUIDv7, as `Uniq.UUID.uuid7()` produces in production. The tab's time
          # range is a bound on the id itself, so a v4 id sorts outside the window
          # and the row is never inserted.
          id: Uniq.UUID.uuid7(),
          method: "GET",
          url: url,
          status_code: 200,
          response_time_us: 1000,
          upstream_protocol: "HTTP/1.1",
          client_protocol: "HTTP/1.1",
          request_headers: %{},
          response_headers: %{},
          query_params: %{},
          request_body_preview: nil,
          response_body_preview: nil,
          request_body_size: 0,
          response_body_size: 20,
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now(),
          direction: :forward,
          pipelines_applied: false,
          applied_pipeline_ids: []
        },
        overrides
      )

    send(
      view.pid,
      {:stream_batch, :http_exchanges,
       %{messages: [{:new_exchange, exchange}], count: 1, dropped: 0}}
    )

    # Force a round-trip so the LiveView processes the message before we read
    render(view)
    exchange
  end

  describe "URL filter applied at mount (from URL params)" do
    test "a non-matching live exchange is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?url=translate-sapi%2Fv1%2Fping")
      render_async(view, 5_000)

      broadcast_exchange(view, @other_url)

      html = render(view)
      refute html =~ "eu1.ingest.example.com"
    end

    test "a matching live exchange is shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?url=translate-sapi%2Fv1%2Fping")
      render_async(view, 5_000)

      broadcast_exchange(view, @matching_url)

      html = render(view)
      assert html =~ "translate-sapi/v1/ping"
    end
  end

  describe "URL filter applied through the form" do
    test "a non-matching live exchange is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"url" => "translate-sapi/v1/ping"}})
      |> render_change()

      broadcast_exchange(view, @other_url)

      html = render(view)
      refute html =~ "eu1.ingest.example.com"
    end

    test "a narrowed filter applies before the debounce elapses", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      # The FIRST change takes the immediate path (switching away from the
      # defaults counts as clearing a field). A second text-only change with
      # nothing cleared is what actually gets debounced by 300ms before the
      # DB reload — live matching must use the new filter meanwhile, not the
      # one from before the debounce window.
      view
      |> form("#filter-form", %{"filters" => %{"url" => "ingest"}})
      |> render_change()

      # "ingest" matches the other URL, so it is visible at this point
      broadcast_exchange(view, @other_url)
      assert render(view) =~ "eu1.ingest.example.com"

      view
      |> form("#filter-form", %{"filters" => %{"url" => "translate-sapi/v1/ping"}})
      |> render_change()

      # This URL matches the PREVIOUS filter ("ingest") but not the new one,
      # so a stale filters_lowercase admits it — and it is distinct from the
      # row already streamed, so the assertion cannot pass by accident.
      broadcast_exchange(view, "https://second.ingest.example.test/nope")

      refute render(view) =~ "second.ingest.example.test"
    end

    test "a matching live exchange is shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"url" => "translate-sapi/v1/ping"}})
      |> render_change()

      broadcast_exchange(view, @matching_url)

      assert render(view) =~ "translate-sapi/v1/ping"
    end
  end

  describe "URL filter ignores the query string" do
    # The row renders `display_url/1`, which drops everything from the first
    # `?`. Matching the hidden half showed rows that had no visible trace of
    # the search term — a Google omnibox request read `.../complete/search`
    # while matching `application` on `?q=azure+application+insights`.
    @query_only_url "https://www.google.com/complete/search?q=azure+application+insights"

    test "a live exchange whose term is only in the query string is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?url=application")
      render_async(view, 5_000)

      broadcast_exchange(view, @query_only_url)

      refute render(view) =~ "complete/search"
    end

    test "the same exchange still matches on its path", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?url=complete%2Fsearch")
      render_async(view, 5_000)

      broadcast_exchange(view, @query_only_url)

      assert render(view) =~ "complete/search"
    end
  end

  describe "method filter" do
    test "a live exchange with a non-matching method is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?methods=POST")
      render_async(view, 5_000)

      broadcast_exchange(view, @other_url, %{method: "GET"})

      refute render(view) =~ "eu1.ingest.example.com"
    end
  end

  describe "clearing filters" do
    test "live exchanges are shown again after the filter is cleared", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?url=translate-sapi%2Fv1%2Fping")
      render_async(view, 5_000)

      # Filtered out while the filter is active
      broadcast_exchange(view, @other_url)
      refute render(view) =~ "eu1.ingest.example.com"

      view |> element(~s{button[aria-label="Clear Filters"]}) |> render_click()

      # A stale filters_lowercase would keep hiding this one
      broadcast_exchange(view, @other_url)
      assert render(view) =~ "eu1.ingest.example.com"
    end
  end

  describe "pending (in-flight) requests" do
    test "a non-matching pending request is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?url=translate-sapi%2Fv1%2Fping")
      render_async(view, 5_000)

      request = %{
        # UUIDv7, as `Uniq.UUID.uuid7()` produces in production. The tab's time
        # range is a bound on the id itself, so a v4 id sorts outside the window
        # and the row is never inserted.
        id: Uniq.UUID.uuid7(),
        method: "GET",
        url: @other_url,
        requested_at: DateTime.utc_now(),
        request_headers: %{},
        query_params: %{},
        client_ip: "127.0.0.1",
        client_protocol: "HTTP/1.1",
        pipelines_applied: false,
        applied_pipeline_ids: [],
        direction: :forward
      }

      send(
        view.pid,
        {:stream_batch, :http_exchanges,
         %{messages: [{:new_request, request}], count: 1, dropped: 0}}
      )

      # The pending row is held back briefly (HttpTab's @pending_defer_ms), and
      # each deferred row carries its own deadline, so the real timer has to
      # run: without it this would pass whether the filter worked or not. The
      # flush goes parent -> send_update, hence the extra round-trip.
      Process.sleep(HttpTab.pending_defer_ms() + 150)
      render(view)

      refute render(view) =~ "eu1.ingest.example.com"
    end
  end
end
