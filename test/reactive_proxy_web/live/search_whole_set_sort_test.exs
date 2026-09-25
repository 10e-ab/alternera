defmodule ReactiveProxyWeb.SearchWholeSetSortTest do
  @moduledoc """
  A column sort on a paused scan.

  Every search is a chunked scan that pauses once the page is full, and the
  scan sorts what it has scanned. That is exact when the scan reached the
  bottom of the range and wrong otherwise: the fastest exchange may be one
  the scan never got to. So once the timeline's count shows the set to be
  under the sort threshold, the page runs one sorted query over the whole
  set and swaps the rows in. The fixture makes the two orders differ: the
  row with the smallest response time is the OLDEST, and a scan in chunks of
  10 and then 20 (bounds inclusive, so the second chunk holds 21) pauses at
  31 of 32 rows with that one still unscanned.
  """
  # async: false — overrides the global :search_initial_chunk_size app env
  # so the scan spans chunks; a concurrent search test would see it.
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  @rows 32
  @marker "whole-set-sort.example.test"

  setup do
    previous = Application.get_env(:reactive_proxy, :search_initial_chunk_size)
    Application.put_env(:reactive_proxy, :search_initial_chunk_size, 10)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:reactive_proxy, :search_initial_chunk_size, previous),
        else: Application.delete_env(:reactive_proxy, :search_initial_chunk_size)
    end)

    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-whole-set-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    # Oldest first, response time growing with recency: the fastest row (r-1)
    # is the oldest and the newest (r-32) the slowest.
    for i <- 1..@rows do
      exchange(tenant, "https://#{@marker}/r-#{i}", i * 1_000)
      Process.sleep(2)
    end

    {:ok, user: user, tenant: tenant}
  end

  test "a persisted column sort is re-run over the whole set once the count lands", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} =
      live(
        log_in_user(conn, user),
        "/search?url=#{@marker}&time_range=60&search_sort=response_time_us&search_dir=asc"
      )

    # The scan pauses one row short, and the sort over what it has puts r-2
    # first; the whole-set query, once the count lands, puts r-1 first.
    wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
    await_first(view, "r-1")

    assigns = assigns(view)
    assert assigns.total_count == @rows
    refute assigns.scan_exhausted
    assert length(url_order(view)) == 20

    # The status line drops the scan's figure: the whole set is on screen …
    html = render(view)
    assert html =~ "Showing 20 of 32 results"
    refute html =~ "scanned so far"

    # … and the second page is the database's, not the accumulation's.
    render_click(view, "next_page", %{})
    await_first(view, "r-21")
    assert url_order(view) == Enum.map(21..32, &"r-#{&1}")
  end

  test "a column sort clicked on the paused scan does the same, and Timestamp undoes it", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(log_in_user(conn, user), "/search?url=#{@marker}&time_range=60")

    await_first(view, "r-32")
    # Paused with a page's worth, one row short of the whole set, count in:
    # the count says 32, the scan's figure says it has not fetched them all.
    wait_until(view, &(is_integer(&1.total_count) and not &1.timeline_loading))
    assert render(view) =~ "Showing 20 of 32 results (~30 rows scanned so far)"
    refute assigns(view).scan_exhausted

    render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
    wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
    await_first(view, "r-1")
    html = render(view)
    assert html =~ "Showing 20 of 32 results"
    refute html =~ "scanned so far"

    # Back to Timestamp pages the scan's accumulation again, newest first,
    # with the scan's figure back on the line.
    render_click(view, "sort", %{"field" => "requested_at", "direction" => "desc"})
    await_first(view, "r-32")
    refute assigns(view).whole_set_sort_active
    assert render(view) =~ "Showing 20 of 32 results (~30 rows scanned so far)"
  end

  test "returning to Timestamp while the whole-set query is in flight abandons it", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(log_in_user(conn, user), "/search?url=#{@marker}&time_range=60")
    await_first(view, "r-32")
    wait_until(view, &(is_integer(&1.total_count) and not &1.timeline_loading))

    render_click(view, "sort", %{"field" => "response_time_us", "direction" => "asc"})
    wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))

    # The query answers in milliseconds here, so stage the in-flight state by
    # hand: a live ref and the loading flag, as run_whole_set_sort/1 leaves them.
    stale_ref = make_ref()
    put_assigns(view, %{search_ref: stale_ref, search_loading: true})

    render_click(view, "sort", %{"field" => "requested_at", "direction" => "desc"})
    await_first(view, "r-32")
    assigns = assigns(view)
    refute assigns.whole_set_sort_active
    refute assigns.search_loading
    assert is_nil(assigns.search_ref)

    # The abandoned query's result lands anyway: an empty page under the old
    # ref. It must be rejected, not delivered over the Timestamp page.
    send(view.pid, {:search_result, stale_ref, {[], nil}, nil, 20, 1})
    _ = render(view)
    assert List.first(url_order(view)) == "r-32"
    assert length(url_order(view)) == 20
  end

  defp put_assigns(view, new_assigns) do
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      %{state | socket: %{socket | assigns: Map.merge(socket.assigns, new_assigns)}}
    end)
  end

  defp exchange(tenant, url, response_time_us) do
    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: url,
      status_code: 200,
      response_time_us: response_time_us,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) ->
        :ok

      tries == 0 ->
        flunk(
          "condition never held; last assigns: " <>
            inspect(
              Map.take(assigns, [
                :search_loading,
                :timeline_loading,
                :total_count,
                :whole_set_sort_active,
                :scan_exhausted,
                :accumulated_count
              ])
            )
        )

      true ->
        Process.sleep(20)
        wait_until(view, pred, tries - 1)
    end
  end

  defp await_first(view, slug, tries \\ 400) do
    cond do
      List.first(url_order(view)) == slug ->
        :ok

      tries == 0 ->
        flunk("#{slug} never reached the top; rows: #{inspect(Enum.take(url_order(view), 3))}")

      true ->
        Process.sleep(20)
        await_first(view, slug, tries - 1)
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
