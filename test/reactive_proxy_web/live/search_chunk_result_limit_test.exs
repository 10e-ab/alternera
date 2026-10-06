defmodule ReactiveProxyWeb.SearchChunkResultLimitTest do
  @moduledoc """
  A chunk of the scan that holds more matches than it may return.

  Each chunk query is capped at a result limit (500). A window with more
  matches than that used to lose the rest: the scan moved on to the window's
  lower edge whatever the chunk had returned, and when the window was the
  last one it reported the 500 as the exact count. An unfiltered search over
  a range with fewer rows than one chunk showed "20 of 500" and the older
  rows could not be reached.

  A result-limited chunk now hands the scan on from just below the oldest
  row it kept, by id, and is never the last chunk. The tests shrink the
  limit (`:search_chunk_result_limit`) so a few dozen rows are enough; one
  runs under the real limit.

  Every row matches (the filter is the marker host all of them carry), so a
  chunk's window and its matches are the same rows.
  """
  # async: false — overrides the global :search_chunk_result_limit and
  # :search_initial_chunk_size app env; a concurrent search test would see it.
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Repo
  alias ReactiveProxy.UUIDv7TestHelper

  @marker "chunk-result-limit.example.test"
  # The chart is collapsed so the count on screen is the scan's own.
  @path "/search?url=#{@marker}&time_range=60&timeline_collapsed=true"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-result-limit-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "a last window holding more matches than the limit yields all of them", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    put_search_env(:search_chunk_result_limit, 5)
    seed(tenant, 32)

    {:ok, view, _html} = live(log_in_user(conn, user), @path)

    # One window covers the whole range and each chunk returns 5 of its rows,
    # so the scan pauses with a page's worth and the bottom not reached. The
    # count is not known yet; it must not read as the rows returned so far.
    assigns = wait_until(view, &paused?/1)
    refute assigns.scan_complete
    refute assigns.scan_exhausted
    assert assigns.accumulated_count == 25
    # Five fast chunks, each result-limited: none of them grew the window.
    assert assigns.current_chunk_size == 25_000
    assert assigns.total_count == nil
    assert assigns.has_more_pages
    assert url_order(view) == Enum.map(32..13//-1, &"r-#{&1}")

    # Paging on resumes the scan, which now reaches the oldest row.
    render_click(view, "next_page", %{})
    assigns = wait_until(view, & &1.scan_complete)
    assert assigns.scan_exhausted
    assert assigns.total_count == 32
    assert url_order(view) == Enum.map(12..1//-1, &"r-#{&1}")
    assert render(view) =~ "Showing 12 of 32 results"
  end

  test "a result-limited chunk above the last one does not skip to its window's edge", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    # A window of 10 rows returns 5: the scan has to go on from the 5th, not
    # from the 10th.
    put_search_env(:search_initial_chunk_size, 10)
    put_search_env(:search_chunk_result_limit, 5)
    seed(tenant, 32)

    {:ok, view, _html} = live(log_in_user(conn, user), @path)

    assigns = wait_until(view, &paused?/1)
    assert url_order(view) == Enum.map(32..13//-1, &"r-#{&1}")
    # A result-limited chunk answers fast and moves the scan on by the limit
    # only, so it does not grow the chunk size the way a fast full one does.
    assert assigns.current_chunk_size == 10

    render_click(view, "next_page", %{})
    assigns = wait_until(view, & &1.scan_complete)
    assert assigns.scan_exhausted
    assert assigns.total_count == 32
    assert url_order(view) == Enum.map(12..1//-1, &"r-#{&1}")
  end

  test "more matches than the limit inside one millisecond are all found", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    # The cursor a result-limited chunk leaves is the row's id. A millisecond
    # bound would return the same rows again on every chunk and never finish.
    put_search_env(:search_chunk_result_limit, 5)
    at = DateTime.utc_now() |> DateTime.add(-10, :minute) |> DateTime.truncate(:millisecond)
    Repo.insert_all("http_exchanges", for(i <- 1..12, do: row(tenant, at, i)))

    {:ok, view, _html} = live(log_in_user(conn, user), @path)

    assigns = wait_until(view, & &1.scan_complete)
    assert assigns.scan_exhausted
    assert assigns.total_count == 12
    assert Enum.sort(url_order(view)) == Enum.sort(Enum.map(1..12, &"r-#{&1}"))
  end

  test "under the real limit, a range smaller than one chunk is not cut at 500", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    seed(tenant, 620)

    {:ok, view, _html} = live(log_in_user(conn, user), @path)

    assigns = wait_until(view, &paused?/1)
    refute assigns.scan_complete
    assert assigns.accumulated_count == 500
    assert assigns.total_count == nil
    refute render(view) =~ "of 500 results"

    # The tree loads a page of 1000, so switching to it resumes the scan and
    # runs it to the bottom of the range.
    render_click(view, "set_view_mode", %{"mode" => "tree"})
    assigns = wait_until(view, & &1.scan_complete)
    assert assigns.scan_exhausted
    assert assigns.accumulated_count == 620
    assert assigns.total_count == 620

    assert assigns.accumulated_results |> Enum.map(&slug(&1.url)) ==
             Enum.map(620..1//-1, &"r-#{&1}")
  end

  describe "the rows-scanned figure while a chunk is in flight" do
    alias ReactiveProxyWeb.SearchLive

    @scan %{search_loading: true, rows_scanned: 60_000, current_chunk_size: 25_000}

    test "counts a chunk's window for a chunk that starts at a window's edge" do
      at_edge = Map.put(@scan, :next_chunk_upper, ~U[2026-10-03 12:00:00.000Z])
      assert SearchLive.rows_scanned_estimate(at_edge) == 85_000
    end

    test "counts the result limit for a chunk that continues a result-limited one" do
      # Such a chunk adds the limit when it lands, so estimating it at the
      # window made the figure fall back by a chunk size at every step.
      continuing = Map.put(@scan, :next_chunk_upper, {:before_id, Ecto.UUID.generate()})
      assert SearchLive.rows_scanned_estimate(continuing) == 60_500

      put_search_env(:search_chunk_result_limit, 5)
      assert SearchLive.rows_scanned_estimate(continuing) == 60_005
    end

    test "adds nothing when no chunk is in flight" do
      paused = %{@scan | search_loading: false}
      assert SearchLive.rows_scanned_estimate(Map.put(paused, :next_chunk_upper, nil)) == 60_000
    end
  end

  # -- Helpers --

  defp put_search_env(key, value) do
    previous = Application.get_env(:reactive_proxy, key)
    Application.put_env(:reactive_proxy, key, value)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:reactive_proxy, key, previous),
        else: Application.delete_env(:reactive_proxy, key)
    end)
  end

  # `count` rows a millisecond apart, r-1 the oldest. The ids carry the
  # timestamps the scan orders and bounds by, so they are placed explicitly.
  defp seed(tenant, count) do
    base = DateTime.utc_now() |> DateTime.add(-10, :minute) |> DateTime.truncate(:millisecond)
    rows = for i <- 1..count, do: row(tenant, DateTime.add(base, i, :millisecond), i)
    Repo.insert_all("http_exchanges", rows)
  end

  defp row(tenant, %DateTime{} = at, i) do
    naive = DateTime.to_naive(at)

    %{
      id: at |> UUIDv7TestHelper.uuid7_from_datetime() |> Ecto.UUID.dump!(),
      tenant_id: Ecto.UUID.dump!(tenant.id),
      method: "GET",
      url: "https://#{@marker}/r-#{i}",
      status_code: 200,
      requested_at: naive,
      created_at: naive,
      pipelines_applied: false
    }
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # A scan that has started and has nothing in flight.
  defp paused?(assigns), do: assigns.chunked_search_active and not assigns.search_loading

  # The scan runs in Tasks; poll the LiveView's state until `pred` holds and
  # return the assigns that satisfied it.
  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) ->
        assigns

      tries == 0 ->
        flunk(
          "condition never held; last assigns: " <>
            inspect(
              Map.take(assigns, [
                :search_loading,
                :scan_complete,
                :scan_exhausted,
                :accumulated_count,
                :total_count,
                :next_chunk_upper
              ])
            )
        )

      true ->
        Process.sleep(20)
        wait_until(view, pred, tries - 1)
    end
  end

  # Last path segment of each rendered row URL, in render order.
  defp url_order(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|[data-col-id="url"] span[data-title-from-text]|)
    |> Enum.map(&Floki.text/1)
    |> Enum.map(&slug/1)
  end

  defp slug(url), do: url |> String.trim() |> String.split("/") |> List.last()
end
