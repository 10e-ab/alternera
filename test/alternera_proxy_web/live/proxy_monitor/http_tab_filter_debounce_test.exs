defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabFilterDebounceTest do
  @moduledoc """
  Typing in a text filter must not run a database query per keystroke.

  `handle_event("update_filters", ...)` holds text changes for
  @debounce_ms and reloads once when the typing stops, but clearing a field
  skips the wait so the rows come straight back.

  The debounce had been dead since `clearing_filter?/2` started reading a
  key's absence from the `phx-change` payload as the field being cleared.
  The tab's filter map carries `"row_limit"`, which has no input in
  `#filter-form`, so every change reported a clear, `should_debounce` was
  always false, and `apply_filters_immediately/2` ran a full query on every
  character typed. These tests pin both halves of the behaviour.

  Timing: the assertions that the reload has *not* happened yet run
  immediately after `render_change/1`, well inside the 300 ms window.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.ListFixtures
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  @table "#http-exchanges-stream"
  @loading ~s(#http-tab[data-loading])

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Filter Debounce User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    keep = create_http_exchange(tenant, %{url: "https://api.example.com/metrics/ping"})
    drop = create_http_exchange(tenant, %{url: "https://cdn.example.net/export/v1"})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, keep: keep, drop: drop}
  end

  defp change_filters(view, filters) do
    view |> form("#filter-form", %{"filters" => filters}) |> render_change()
    view
  end

  describe "typing in a text filter" do
    test "holds the reload and shows the loading state", %{conn: conn, keep: keep, drop: drop} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      change_filters(view, %{"url" => "metrics"})

      # Still the unfiltered rows: the query has not run yet.
      assert MapSet.new(visible_row_ids(view, @table)) == MapSet.new([keep.id, drop.id])
      assert has_element?(view, @loading)

      settle_filters(view)

      assert visible_row_ids(view, @table) == [keep.id]
      refute has_element?(view, @loading)
    end

    # Each change cancels the pending timer and mints a fresh `filter_ref`, so
    # a timer that fires late is dropped as stale. The two values select
    # DIFFERENT rows, so a stale one winning is visible rather than silent.
    #
    # This pins the cancel/stale-ref handling, not the debounce itself — the
    # test above is what fails if the debounce stops engaging.
    test "the last value of a burst is the one applied", %{conn: conn, keep: keep} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> change_filters(%{"url" => "export"})
      |> change_filters(%{"url" => "metrics"})

      settle_filters(view)

      assert visible_row_ids(view, @table) == [keep.id]
    end
  end

  describe "the active-filter state during the debounce window" do
    # The count is derived from the filters, not from the query answering
    # them, so it must not wait 300 ms: the filter's label turns amber at
    # once, and a disabled Clear button beside it would contradict that.
    test "Clear is usable before the reload has run", %{conn: conn, keep: keep, drop: drop} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      change_filters(view, %{"url" => "metrics"})

      assert has_element?(view, @loading)

      # render_click/1 raises if the button is disabled.
      view |> element("[phx-click='clear_filters']") |> render_click()

      assert MapSet.new(visible_row_ids(view, @table)) == MapSet.new([keep.id, drop.id])
    end
  end

  describe "clearing a text filter" do
    test "applies at once, without waiting out the debounce", %{
      conn: conn,
      keep: keep,
      drop: drop
    } do
      {:ok, view, _html} = live(conn, "/monitor?url=metrics")
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == [keep.id]

      change_filters(view, %{"url" => ""})

      # No wait: both rows are back and nothing is loading.
      assert MapSet.new(visible_row_ids(view, @table)) == MapSet.new([keep.id, drop.id])
      refute has_element?(view, @loading)
    end
  end

  describe "non-text filters" do
    test "a select applies at once", %{conn: conn, keep: keep, drop: drop} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      change_filters(view, %{"termination" => "completed"})

      assert MapSet.new(visible_row_ids(view, @table)) == MapSet.new([keep.id, drop.id])
      refute has_element?(view, @loading)
    end
  end
end
