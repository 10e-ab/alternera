defmodule AlterneraProxyWeb.Features.SearchSortRestrictedTest do
  @moduledoc """
  Sorting on the Search page once the result set is too large to sort on an
  unindexed column (`sort_restricted`).

  The restriction is reached for real — more rows than `sort_row_threshold`
  — rather than forced into the LiveView's state. The threshold is global
  application config, so this module is not async and restores it on exit.

  The Timestamp column must stay sortable when restricted: it sorts on the
  indexed primary key. The other columns lock.
  """

  use AlterneraProxyWeb.FeatureCase, async: false

  import AlterneraProxy.TestHelpers

  @table "#http-exchanges-stream"
  @header ~s([data-table-id="http-exchanges-stream"])
  @run ~s(button[aria-label="Run Search"])

  setup %{conn: conn} do
    defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    Application.put_env(
      :alternera_proxy,
      :proxy_defaults,
      Keyword.put(defaults, :sort_row_threshold, 2)
    )

    on_exit(fn -> Application.put_env(:alternera_proxy, :proxy_defaults, defaults) end)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    now = DateTime.utc_now()

    rows =
      for seconds <- [-3, -2, -1] do
        at = DateTime.add(now, seconds, :second)
        create_http_exchange(tenant, %{requested_at: at, responded_at: at})
      end

    newest_first = rows |> Enum.reverse() |> Enum.map(& &1.id)

    {:ok, conn: log_in_user(conn, user), newest_first: newest_first}
  end

  test "Timestamp still sorts both ways and the other columns lock", %{
    conn: conn,
    newest_first: newest_first
  } do
    session =
      conn
      |> visit("/search")
      |> click_button(@run, "Search")
      |> await_rows(@table, newest_first)
      |> assert_has(~s(button[aria-label="Cancel Search"][disabled]), timeout: 5_000)

    # Locked: rendered without the click binding or the button role, and
    # marked by the sortable column's own chevrons, dimmed, not by a padlock.
    session
    |> assert_has(~s(#{@header} [data-col-id="method"][title^="Column sorting is off"]))
    |> refute_has(~s(#{@header} [data-col-id="method"][role="button"]))
    |> assert_has(~s(#{@header} [data-col-id="method"] .hero-chevron-up-down))
    |> refute_has(~s(#{@header} .hero-lock-closed))

    session = click_button(session, ~s(#{@header} [data-col-id="timestamp"]), "Timestamp")
    await_rows(session, @table, Enum.reverse(newest_first))

    session = click_button(session, ~s(#{@header} [data-col-id="timestamp"]), "Timestamp")
    await_rows(session, @table, newest_first)
  end
end
