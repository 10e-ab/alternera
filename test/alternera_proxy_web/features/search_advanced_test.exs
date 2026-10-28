defmodule AlterneraProxyWeb.Features.SearchAdvancedTest do
  @moduledoc """
  The Search page's advanced tab: building a query from conditions, running
  it, and getting the same result back from the URL it encodes into.

  Dragging conditions into a new order needs JavaScript and is not covered
  here. As on the simple tab, every search waits for the page to go idle
  before the next action — see `AlterneraProxyWeb.Features.SearchSimpleTest`
  for why.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  @table "#http-exchanges-stream"
  @run ~s(button[aria-label="Run Search"])

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    now = DateTime.utc_now()

    rows =
      for {status, seconds} <- [{200, -3}, {500, -2}, {404, -1}], into: %{} do
        at = DateTime.add(now, seconds, :second)

        {status,
         create_http_exchange(tenant, %{
           url: "https://api.example.test/#{status}",
           status_code: status,
           requested_at: at,
           responded_at: at
         })}
      end

    {:ok, conn: log_in_user(conn, user), rows: rows}
  end

  test "a condition narrows the rows, survives a reload, and removing it widens them again", %{
    conn: conn,
    rows: rows
  } do
    server_error = [rows[500].id]
    everything = Enum.map([404, 500, 200], &rows[&1].id)

    session =
      conn
      |> visit("/search?search_tab=advanced")
      |> click_button("+ Add Condition")
      |> select("Condition field", option: "Status Code")
      |> select("Condition operator", option: "equals")
      |> fill_in("Condition value", with: "500")
      |> click_button(@run, "Search")
      |> await_search(server_error)

    %URI{query: query} = URI.parse(PhoenixTest.Driver.current_path(session))
    assert %{"advanced_query" => _encoded} = URI.decode_query(query)

    conn
    |> visit(PhoenixTest.Driver.current_path(session))
    |> await_search(server_error)
    |> assert_has(~s(select[aria-label="Condition field"] option[selected]), text: "Status Code")

    session
    |> click_button("Remove condition")
    |> refute_has(~s(select[aria-label="Condition field"]))
    |> click_button(@run, "Search")
    |> await_search(everything)
  end

  defp await_search(session, expected) do
    session
    |> await_rows(@table, expected)
    |> assert_has(~s(button[aria-label="Cancel Search"][disabled]), timeout: 5_000)
  end
end
