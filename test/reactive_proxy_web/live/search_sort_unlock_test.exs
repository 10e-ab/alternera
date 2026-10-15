defmodule ReactiveProxyWeb.SearchSortUnlockTest do
  @moduledoc """
  What lifts the column-sort restriction when no count comes from the
  timeline.

  A sort on an unindexed column is offered only when something proves the
  matching set holds at most `sort_row_threshold` rows. The timeline's count
  used to be the only proof, so with the chart collapsed every column stayed
  locked for good, a 32-row result included. Two more now count:

    * a scan that reached the bottom of the range holds the whole matching
      set, and a column sort over it is exact and runs in memory;
    * a paused scan cannot have more matches than the tenant has rows in the
      date range, and whether those fit the threshold is one boundary lookup
      (the first chunk's own lookup, when that one already covered the
      range). A column sort then runs the whole-set query.

  The scan and the range vouch for a column sort only while the scan is the
  page's source: after Cancel they stop counting. And a count that is given
  up before it finished (the chart collapsed, the watchdog, a failed batch)
  takes its optimistic verdict with it, so the same two take over there.

  The fixture is the one `SearchWholeSetSortTest` uses: the row with the smallest response time is
  the OLDEST, and a scan in chunks of 10 and then 20 pauses at 31 of 32 rows
  with that one unscanned, so a sort over what the scan holds and a sort over
  the whole set put different rows first.
  """
  # async: false — overrides global app env (:search_initial_chunk_size,
  # :search_chunk_result_limit, :proxy_defaults); a concurrent search test
  # would see it.
  use ReactiveProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Repo
  alias ReactiveProxy.UUIDv7TestHelper

  @rows 32
  @marker "sort-unlock.example.test"
  @open_path "/search?url=#{@marker}&time_range=60"
  @path @open_path <> "&timeline_collapsed=true"
  @sorted "&search_sort=response_time_us&search_dir=asc"
  @header ~s([data-table-id="http-exchanges-stream"])
  @off_title "Column sorting is off: the result set is too large, or its size is not known yet. " <>
               "Narrow the time range or filters, or raise the tenant's Search Sort Limit " <>
               "(Settings → Monitor & Search)."

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-sort-unlock-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    # A millisecond apart, response time growing with recency: the fastest
    # row (r-1) is the oldest and the newest (r-32) the slowest.
    base = DateTime.utc_now() |> DateTime.add(-10, :minute) |> DateTime.truncate(:millisecond)
    rows = for i <- 1..@rows, do: row(tenant, DateTime.add(base, i, :millisecond), i)
    Repo.insert_all("http_exchanges", rows)

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  describe "a scan that reached the bottom of the range" do
    test "unlocks the columns, sorts the whole set in memory and knows the exact count", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path)

      assigns = wait_until(view, & &1.scan_complete)
      assert assigns.scan_exhausted
      assert assigns.total_count == @rows
      refute assigns.sort_restricted
      assert render(view) =~ "Showing 20 of 32 results"

      # Sortable: the click binding is there and the "off" title is not.
      assert has_element?(view, ~s(#{@header} [data-col-id="method"][role="button"]))
      refute has_element?(view, ~s(#{@header} [data-col-id="method"][title]))

      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      assert url_order(view) == Enum.map(1..20, &"r-#{&1}")
      # From the rows held, not from a query.
      refute assigns(view).whole_set_sort_active

      render_click(view, "next_page", %{})
      assert url_order(view) == Enum.map(21..32, &"r-#{&1}")
    end

    test "re-applies a column sort kept from an earlier search, and keeps it on a re-run", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path <> @sorted)

      # While the scan runs nothing is known and the page comes newest first;
      # once it has reached the bottom the kept sort orders the delivery.
      assigns = wait_until(view, & &1.scan_complete)
      assert assigns.sort_field == :response_time_us
      refute assigns.sort_restricted
      assert url_order(view) == Enum.map(1..20, &"r-#{&1}")

      render_click(view, "search", %{})
      assigns = wait_until(view, &(&1.scan_complete and not &1.search_loading))
      assert assigns.sort_field == :response_time_us
      assert url_order(view) == Enum.map(1..20, &"r-#{&1}")
    end

    test "stays locked when it holds more rows than the threshold", %{conn: conn} do
      put_sort_row_threshold(20)

      {:ok, view, _html} = live(conn, @path)

      assigns = wait_until(view, & &1.scan_complete)
      assert assigns.scan_exhausted
      assert assigns.total_count == @rows
      assert assigns.sort_restricted
    end
  end

  describe "a paused scan over a range within the threshold" do
    setup do
      put_search_env(:search_initial_chunk_size, 10)
      :ok
    end

    test "unlocks the columns, and a column sort runs the whole-set query", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      # Locked until the range lookup answers; it starts once the page is up.
      assigns = wait_until(view, &(&1.range_within_sort_threshold == true))
      refute assigns.scan_exhausted
      refute assigns.scan_complete
      assert assigns.accumulated_count == @rows - 1
      assert assigns.total_count == nil
      refute assigns.sort_restricted
      assert has_element?(view, ~s(#{@header} [data-col-id="method"][role="button"]))

      # The scan never reached r-1; only the whole-set query can put it first.
      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
      assert url_order(view) == Enum.map(1..20, &"r-#{&1}")

      render_click(view, "next_page", %{})
      assert url_order(view) == Enum.map(21..32, &"r-#{&1}")
    end

    test "re-applies a column sort kept from an earlier search over the whole set", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path <> @sorted)

      wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
      assert assigns(view).range_within_sort_threshold == true
      assert url_order(view) == Enum.map(1..20, &"r-#{&1}")
    end

    test "a switch to another type and back brings the answer with it", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      wait_until(view, &(&1.range_within_sort_threshold == true))

      # The other type starts with nothing known about its own result.
      render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
      assert_patch(view)
      away = assigns(view)
      assert away.range_within_sort_threshold == nil
      assert away.sort_restricted

      render_click(view, "switch_search_type", %{"tab" => "http"})
      assert_patch(view)
      back = assigns(view)
      assert back.range_within_sort_threshold == true
      refute back.sort_restricted
    end

    test "a type left before the lookup answered asks again when it comes back", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      wait_until(view, &(&1.range_within_sort_threshold == true))

      # Racing a real lookup for that window is not reproducible, so the
      # unanswered state is installed directly.
      put_assigns(view, %{range_within_sort_threshold: nil, sort_restricted: true})

      render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
      assert_patch(view)
      render_click(view, "switch_search_type", %{"tab" => "http"})
      assert_patch(view)

      assigns = wait_until(view, &(&1.range_within_sort_threshold == true))
      refute assigns.sort_restricted
    end

    test "a lookup that dies without answering is asked again at the next pause", %{
      conn: conn,
      tenant: tenant
    } do
      # 72 rows: the scan pauses at 31, and again at 71 once paged on.
      base = DateTime.utc_now() |> DateTime.add(-5, :minute) |> DateTime.truncate(:millisecond)
      rows = for i <- 33..72, do: row(tenant, DateTime.add(base, i, :millisecond), i)
      Repo.insert_all("http_exchanges", rows)

      {:ok, view, _html} = live(conn, @path)
      wait_until(view, &(&1.range_within_sort_threshold == true))

      # A lookup on record that has not answered, as one in flight is.
      lookup = staged_lookup(make_ref())

      put_assigns(view, %{
        range_lookup: lookup,
        range_within_sort_threshold: nil,
        sort_restricted: true
      })

      # The suite runs with logging off; this module's is turned on for the
      # two messages below.
      Logger.put_module_level(ReactiveProxyWeb.SearchLive, :warning)
      on_exit(fn -> Logger.delete_module_level(ReactiveProxyWeb.SearchLive) end)

      # A :DOWN that is not the recorded lookup's changes nothing; it goes to
      # the catch-all like any other message the page does not expect.
      stray =
        capture_log(fn ->
          send(view.pid, {:DOWN, make_ref(), :process, lookup.pid, :killed})
          _ = render(view)
        end)

      refute stray =~ "Range lookup"
      assert assigns(view).range_lookup == lookup

      log =
        capture_log(fn ->
          send(view.pid, {:DOWN, lookup.monitor, :process, lookup.pid, :killed})
          _ = render(view)
        end)

      Logger.delete_module_level(ReactiveProxyWeb.SearchLive)
      assert log =~ "Range lookup exited without answering"
      assigns = assigns(view)
      assert assigns.range_lookup == nil
      assert assigns.range_within_sort_threshold == nil
      assert assigns.sort_restricted

      render_click(view, "next_page", %{})
      assigns = wait_until(view, &(&1.range_within_sort_threshold == true))
      refute assigns.scan_complete
      refute assigns.sort_restricted
    end

    test "the first chunk's own boundary lookup can be the answer", %{conn: conn} do
      # One window covers the whole range, and it comes back result-limited
      # with a page's worth: the scan pauses, and "fewer than a chunk of rows
      # in the range" is already known.
      put_search_env(:search_initial_chunk_size, 100)
      put_search_env(:search_chunk_result_limit, 25)

      {:ok, view, _html} = live(conn, @path <> @sorted)

      wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
      assigns = assigns(view)
      assert assigns.range_within_sort_threshold == true
      assert assigns.accumulated_count == 25
      refute assigns.scan_complete
      assert url_order(view) == Enum.map(1..20, &"r-#{&1}")
    end
  end

  describe "a paused scan over a range above the threshold" do
    setup do
      put_search_env(:search_initial_chunk_size, 10)
      put_sort_row_threshold(20)
      :ok
    end

    test "keeps the columns locked and refuses a column sort", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      assigns = wait_until(view, &(&1.range_within_sort_threshold == false))
      refute assigns.scan_exhausted
      assert assigns.sort_restricted

      # Off: the title says why, the click binding is gone, and what marks it
      # is the sortable column's own chevrons, not a padlock.
      method = ~s(#{@header} [data-col-id="method"])
      assert has_element?(view, ~s(#{method}[title="#{@off_title}"]))
      refute has_element?(view, ~s(#{method}[role="button"]))
      assert has_element?(view, ~s(#{method} .hero-chevron-up-down))
      refute has_element?(view, ~s(#{@header} .hero-lock-closed))
      # Timestamp sorts on the primary key and stays available.
      assert has_element?(view, ~s(#{@header} [data-col-id="timestamp"][role="button"]))

      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      assigns = assigns(view)
      assert assigns.sort_field == :requested_at
      refute assigns.whole_set_sort_active
      assert List.first(url_order(view)) == "r-32"
    end

    test "ignores a range answer that belongs to another search", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      wait_until(view, &(&1.range_within_sort_threshold == false))

      # A lookup for a superseded search answers under a ref this search
      # never minted.
      send(view.pid, {:range_within_sort_threshold, make_ref(), true})
      _ = render(view)

      assigns = assigns(view)
      assert assigns.range_within_sort_threshold == false
      assert assigns.sort_restricted
    end

    test "cancelling drops a lookup in flight, and its late answer unlocks nothing", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path)
      wait_until(view, &(&1.range_within_sort_threshold == false))

      stale_ref = make_ref()

      put_assigns(view, %{
        range_lookup: staged_lookup(stale_ref),
        range_within_sort_threshold: nil
      })

      render_click(view, "cancel_search", %{})
      assert assigns(view).range_lookup == nil

      send(view.pid, {:range_within_sort_threshold, stale_ref, true})
      _ = render(view)

      assigns = assigns(view)
      assert assigns.range_within_sort_threshold == nil
      assert assigns.sort_restricted
    end

    test "a new search forgets the answer and the lookup of the one before", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      wait_until(view, &(&1.range_within_sort_threshold == false))

      # Stage a lookup still in flight for the search on screen, then search
      # again: its answer must not reach the new search.
      stale_ref = make_ref()

      put_assigns(view, %{
        range_lookup: staged_lookup(stale_ref),
        range_within_sort_threshold: nil
      })

      render_click(view, "search", %{})
      send(view.pid, {:range_within_sort_threshold, stale_ref, true})
      _ = render(view)
      refute assigns(view).range_within_sort_threshold == true

      assigns = wait_until(view, &(&1.range_within_sort_threshold == false))
      assert assigns.sort_restricted
    end
  end

  describe "after Cancel" do
    test "a finished scan no longer vouches for a column sort", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      assigns = wait_until(view, & &1.scan_complete)
      refute assigns.sort_restricted

      # Nothing is in flight; the command palette offers Cancel all the same.
      render_click(view, "cancel_search", %{})
      assert assigns(view).sort_restricted
      assert_column_sort_refused(view)
    end

    test "a paused scan's range answer no longer vouches for one", %{conn: conn} do
      put_search_env(:search_initial_chunk_size, 10)

      {:ok, view, _html} = live(conn, @path)
      assigns = wait_until(view, &(&1.range_within_sort_threshold == true))
      refute assigns.sort_restricted

      render_click(view, "cancel_search", %{})
      assert assigns(view).sort_restricted
      assert_column_sort_refused(view)
    end

    test "a column sort the scan vouched for goes back to the default, from the rows held", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path <> @sorted)
      wait_until(view, & &1.scan_complete)
      assert List.first(url_order(view)) == "r-1"

      render_click(view, "cancel_search", %{})
      # The re-delivery is a message the handler sends itself.
      assigns = wait_until(view, &(&1.sort_field == :requested_at and &1.search_ref == nil))
      assert assigns.sort_restricted
      refute assigns.search_loading
      assert url_order(view) == Enum.map(32..13//-1, &"r-#{&1}")
    end
  end

  describe "a count given up before it finished, the range within the threshold" do
    setup do
      put_search_env(:search_initial_chunk_size, 10)
      :ok
    end

    test "collapsing the chart hands the column sort to the range lookup", %{conn: conn} do
      view = paused_with_unfinished_count(conn)

      # Sorted while the count is outstanding: over what the scan holds.
      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      assert List.first(url_order(view)) == "r-2"

      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      # No count is coming, so its optimistic verdict is gone; the range
      # lookup answers instead and the kept sort gets the whole set.
      assigns = wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
      assert assigns.count_within_sort_threshold == nil
      assert assigns.range_within_sort_threshold == true
      assert assigns.total_count == nil
      assert assigns.sort_field == :response_time_us
      refute assigns.sort_restricted
      assert url_order(view) == Enum.map(1..20, &"r-#{&1}")
    end

    test "collapsing stops a count that is already running", %{conn: conn} do
      view = paused_with_unfinished_count(conn, parked: false)
      %{timeline_load_ref: load_ref, timeline_graph: graph} = assigns(view)

      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      assigns = wait_until(view, &(&1.range_within_sort_threshold == true))
      assert assigns.timeline_load_ref != load_ref
      assert assigns.count_within_sort_threshold == nil
      assert assigns.total_count == nil

      # A batch of the stopped count that lands anyway counts for nothing.
      send(
        view.pid,
        {:timeline_batch_result, {:ok, [], nil}, %{load_ref: load_ref, graph_type: graph}, false,
         graph}
      )

      _ = render(view)
      assigns = assigns(view)
      assert assigns.count_within_sort_threshold == nil
      assert assigns.total_count == nil
    end

    test "a failed batch does the same", %{conn: conn} do
      view = paused_with_unfinished_count(conn, parked: false)
      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      %{timeline_load_ref: load_ref, timeline_graph: graph} = assigns(view)

      send(
        view.pid,
        {:timeline_batch_result, {:error, :boom}, %{load_ref: load_ref, graph_type: graph}, true,
         graph}
      )

      assigns = wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
      assert assigns.count_within_sort_threshold == nil
      assert assigns.range_within_sort_threshold == true
      assert List.first(url_order(view)) == "r-1"
    end

    test "a count that had finished keeps its verdict when the chart is collapsed", %{conn: conn} do
      {:ok, view, _html} = live(conn, @open_path)
      wait_until(view, &count_settled?/1)

      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      assigns = assigns(view)
      assert assigns.count_within_sort_threshold == true
      assert assigns.total_count == @rows
      assert assigns.range_lookup == nil
      refute assigns.sort_restricted
    end
  end

  describe "a count given up before it finished, the range above the threshold" do
    setup do
      put_search_env(:search_initial_chunk_size, 10)
      put_sort_row_threshold(20)
      :ok
    end

    test "collapsing the chart puts a column sort back once the lookup has refused it", %{
      conn: conn
    } do
      view = paused_with_unfinished_count(conn)
      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
      assert List.first(url_order(view)) == "r-2"

      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      assigns = wait_until(view, &sort_put_back?/1)
      assert assigns.count_within_sort_threshold == nil
      assert assigns.range_within_sort_threshold == false
      assert assigns.sort_restricted
      assert assigns.current_page == 1
      assert url_order(view) == Enum.map(32..13//-1, &"r-#{&1}")
    end

    test "it is put back at once when the range had already answered", %{conn: conn} do
      view = paused_with_unfinished_count(conn)
      put_assigns(view, %{range_within_sort_threshold: false})
      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})

      render_click(view, "toggle_timeline", %{})
      assert_patch(view)
      # Nothing was asked: the answer was there.
      assert assigns(view).range_lookup == nil

      assigns = wait_until(view, &sort_put_back?/1)
      assert assigns.sort_restricted
      assert List.first(url_order(view)) == "r-32"
    end

    test "the watchdog does the same as the collapse", %{conn: conn} do
      view = paused_with_unfinished_count(conn, parked: false)
      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})

      send(view.pid, {:timeline_load_timeout, assigns(view).timeline_load_ref})
      assigns = wait_until(view, &sort_put_back?/1)
      assert assigns.count_within_sort_threshold == nil
      assert assigns.range_within_sort_threshold == false
      assert assigns.total_count == nil
      assert assigns.sort_restricted
      assert List.first(url_order(view)) == "r-32"
    end

    test "a running count that had crossed the threshold keeps its verdict", %{conn: conn} do
      view = paused_with_unfinished_count(conn)
      put_assigns(view, %{count_within_sort_threshold: false, sort_restricted: true})

      render_click(view, "toggle_timeline", %{})
      assert_patch(view)

      assigns = assigns(view)
      assert assigns.count_within_sort_threshold == false
      assert assigns.sort_restricted
      # Proven over: there is nothing for the range to settle.
      assert assigns.range_lookup == nil
    end
  end

  describe "without a date range" do
    test "a paused scan stays locked and asks nothing", %{conn: conn} do
      put_search_env(:search_initial_chunk_size, 10)

      {:ok, view, _html} =
        live(conn, "/search?url=#{@marker}&time_range=&timeline_collapsed=true")

      assigns = wait_until(view, &(&1.chunked_search_active and not &1.search_loading))
      assert assigns.chunked_date_range == {nil, nil}
      refute assigns.scan_complete
      assert assigns.range_lookup == nil
      assert assigns.range_within_sort_threshold == nil
      assert assigns.sort_restricted
    end
  end

  # -- Helpers --

  # A lookup on record as in flight. The pid is no task of the supervisor and
  # the monitor is no monitor, so killing and demonitoring it are no-ops.
  defp staged_lookup(ref) do
    %{ref: ref, pid: spawn(fn -> :ok end), monitor: make_ref(), owes_sort_reset: false}
  end

  # A chart-open search whose scan has paused, with the count put back to
  # what it is before it lands: parked behind the results (or loading), the
  # verdict optimistic, the columns unlocked. Racing a real count for that
  # window is not reproducible, so the state is installed directly once the
  # real count has finished and left the scan paused.
  defp paused_with_unfinished_count(conn, opts \\ []) do
    {:ok, view, _html} = live(conn, @open_path)
    assigns = wait_until(view, &count_settled?/1)
    refute assigns.scan_complete

    pending =
      if Keyword.get(opts, :parked, true), do: %{load_ref: assigns.timeline_load_ref}

    put_assigns(view, %{
      timeline_pending_request: pending,
      timeline_loading: true,
      total_count: :loading,
      count_within_sort_threshold: true,
      sort_restricted: false
    })

    view
  end

  defp count_settled?(assigns) do
    assigns.chunked_search_active and not assigns.search_loading and
      not assigns.timeline_loading and is_integer(assigns.total_count) and
      assigns.search_ref == nil
  end

  # The default sort is back and the page has been re-delivered.
  defp sort_put_back?(assigns) do
    assigns.sort_field == :requested_at and assigns.search_ref == nil and
      assigns.range_lookup == nil
  end

  # A click on a column header changes nothing: no sort, no query.
  defp assert_column_sort_refused(view) do
    before = url_order(view)
    render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})

    assigns = assigns(view)
    assert assigns.sort_field == :requested_at
    refute assigns.whole_set_sort_active
    refute assigns.search_loading
    assert url_order(view) == before
  end

  defp put_search_env(key, value) do
    previous = Application.get_env(:reactive_proxy, key)
    Application.put_env(:reactive_proxy, key, value)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:reactive_proxy, key, previous),
        else: Application.delete_env(:reactive_proxy, key)
    end)
  end

  defp put_sort_row_threshold(threshold) do
    defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

    Application.put_env(
      :reactive_proxy,
      :proxy_defaults,
      Keyword.put(defaults, :sort_row_threshold, threshold)
    )

    on_exit(fn -> Application.put_env(:reactive_proxy, :proxy_defaults, defaults) end)
  end

  defp put_assigns(view, new_assigns) do
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      %{state | socket: %{socket | assigns: Map.merge(socket.assigns, new_assigns)}}
    end)
  end

  # The ids carry the timestamps the scan orders and bounds by, so they are
  # placed explicitly rather than left to `uuidv7()`.
  defp row(tenant, %DateTime{} = at, i) do
    naive = DateTime.to_naive(at)

    %{
      id: at |> UUIDv7TestHelper.uuid7_from_datetime() |> Ecto.UUID.dump!(),
      tenant_id: Ecto.UUID.dump!(tenant.id),
      method: "GET",
      url: "https://#{@marker}/r-#{i}",
      status_code: 200,
      response_time_us: i * 1_000,
      requested_at: naive,
      created_at: naive,
      pipelines_applied: false
    }
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # The scan and the range lookup run in Tasks; poll the LiveView's state
  # until `pred` holds and return the assigns that satisfied it.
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
                :sort_restricted,
                :count_within_sort_threshold,
                :range_within_sort_threshold,
                :range_lookup,
                :whole_set_sort_active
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
    |> Enum.map(&(&1 |> String.trim() |> String.split("/") |> List.last()))
  end
end
