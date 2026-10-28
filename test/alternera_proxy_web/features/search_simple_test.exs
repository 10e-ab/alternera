defmodule AlterneraProxyWeb.Features.SearchSimpleTest do
  @moduledoc """
  The Search page's simple tab, driven through its form and table headers.

  Search differs from the other lists in one deliberate way: a filter change
  rewrites the URL at once but does not run the search. The search runs on
  the Search button, or on arrival when the URL already carries filters (a
  deep link). The first test pins that, so a change to it is a decision and
  not an accident.

  Results arrive from a task after the event that asked for them, so every
  row read waits, through `await_search/2`. That also waits for the page to
  go idle — Cancel Search disabled — before the test moves on. It has to: a
  search started while the previous one's timeline is still counting kills
  that task mid-query, and in an async test every task shares the test's one
  sandbox connection, which the kill breaks. In production each task has its
  own pooled connection, so this is a test constraint, not a page defect.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  @table "#http-exchanges-stream"
  @form "#filter-form"
  @run ~s(button[aria-label="Run Search"])

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    now = DateTime.utc_now()

    # Oldest first. The default order is newest first, and response times run
    # the other way, so a time sort and a response-time sort never agree.
    rows = %{
      orders_slow: exchange(tenant, now, -3, "https://shop.example.test/orders/slow", 900_000),
      billing: exchange(tenant, now, -2, "https://shop.example.test/billing", 500_000),
      orders_fast: exchange(tenant, now, -1, "https://shop.example.test/orders/fast", 100_000)
    }

    {:ok, conn: log_in_user(conn, user), rows: rows}
  end

  describe "the simple tab" do
    test "nothing runs until Search is pressed, and a typed filter waits for it too", %{
      conn: conn,
      rows: r
    } do
      session = visit(conn, "/search")
      assert rows(session) == []

      session = session |> click_button(@run, "Search") |> await_search(all(r))

      # The search above patched the URL too; take the latest patch.
      session = session |> within(@form, &fill_in(&1, "URL", with: "orders")) |> settle_path()
      assert_url(session, "/search", query_params: url_params(session, %{"url" => "orders"}))
      assert rows(session) == all(r), "a typed filter must not re-run the search on its own"

      session
      |> click_button(@run, "Search")
      |> await_search(ids(r, [:orders_fast, :orders_slow]))
    end

    test "a deep link runs the search and fills the field in", %{conn: conn, rows: r} do
      conn
      |> visit("/search?url=orders")
      |> await_search(ids(r, [:orders_fast, :orders_slow]))
      |> assert_has(~s(#{@form} input[name="filters[url]"][value="orders"]))
    end

    test "Clear empties the fields, and the next search lists everything", %{
      conn: conn,
      rows: r
    } do
      conn
      |> visit("/search?url=orders")
      |> await_search(ids(r, [:orders_fast, :orders_slow]))
      |> click_button(~s(#{@form} button[aria-label="Clear Filters"]), "Clear")
      |> assert_has(~s(#{@form} input[name="filters[url]"][value=""]))
      |> click_button(@run, "Search")
      |> await_search(all(r))
    end
  end

  describe "sorting" do
    test "the Timestamp header flips the order on every click", %{conn: conn, rows: r} do
      session = conn |> visit("/search") |> click_button(@run, "Search")
      await_search(session, all(r))

      session = sort_by(session, "Timestamp")
      await_search(session, Enum.reverse(all(r)))

      session = sort_by(session, "Timestamp")
      await_search(session, all(r))
    end

    # A text filter sends the search through the chunked scanner, whose
    # in-memory pages used to ignore the sort entirely.
    test "a sort with a text filter active orders the rows and survives a reload", %{
      conn: conn,
      rows: r
    } do
      slowest_first = ids(r, [:orders_slow, :orders_fast])

      session =
        conn
        |> visit("/search?url=orders")
        |> await_search(ids(r, [:orders_fast, :orders_slow]))
        |> sort_by("Time")
        |> sort_by("Time")
        |> await_search(slowest_first)

      conn
      |> visit(PhoenixTest.Driver.current_path(session))
      |> await_search(slowest_first)
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp await_search(session, expected) do
    session
    |> await_rows(@table, expected)
    |> assert_has(~s(button[aria-label="Cancel Search"][disabled]), timeout: 5_000)
  end

  # By the header's column id, with its label as the text: "Time" alone also
  # matches "Timestamp", and the timeline has a "Response Time" graph button
  # that an unscoped click would press instead of sorting.
  defp sort_by(session, label) do
    click_button(
      session,
      ~s([data-table-id="http-exchanges-stream"] [data-col-id="#{String.downcase(label)}"]),
      label
    )
  end

  defp all(r), do: ids(r, [:orders_fast, :billing, :orders_slow])

  defp ids(r, keys), do: Enum.map(keys, &Map.fetch!(r, &1).id)

  # The page keeps unrelated params (tab, time range) in the URL alongside
  # the filters; the assertion is about the filter being there and nothing
  # else changing.
  defp url_params(session, expected) do
    %URI{query: query} = URI.parse(PhoenixTest.Driver.current_path(session))

    query
    |> URI.decode_query()
    |> Map.merge(expected)
  end

  defp exchange(tenant, now, seconds, url, response_time_us) do
    at = DateTime.add(now, seconds, :second)

    create_http_exchange(tenant, %{
      url: url,
      response_time_us: response_time_us,
      requested_at: at,
      responded_at: at
    })
  end
end
