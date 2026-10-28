defmodule AlterneraProxyWeb.Components.StreamTableEmptyStateTest do
  @moduledoc """
  A live row inserted into a full stream-backed table keeps the page full
  and keeps the table's empty state.

  The empty state was a `hidden only:block` div inside the stream
  container. LiveView's client counts a positive `at:` and `limit:` over
  every child of that container, the div included, so the monitor tabs'
  `stream_insert(..., at: 0, limit: 20)`:

    * kept 20 children, one of them the div: a full page showed 19 rows
      after its first live row;
    * pushed the div down one place per insert until the limit removed it,
      after which an emptied table showed nothing at all.

  The empty state now sits after the container, not inside it.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures
  import AlterneraProxyWeb.ListHelpers

  @table "#http-exchanges-stream"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Stream Empty State User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp live_exchange(i) do
    %{
      id: Uniq.UUID.uuid7(),
      method: "GET",
      url: "https://live.example.test/#{i}",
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
      response_body_size: 0,
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now(),
      direction: :forward,
      pipelines_applied: false,
      applied_pipeline_ids: []
    }
  end

  test "a live row on a full page pushes the oldest row off, leaving 20",
       %{conn: conn, tenant: tenant} do
    listed =
      for i <- 1..20, do: create_http_exchange(tenant, %{url: "https://db.example.test/#{i}"})

    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    assert length(visible_row_ids(view, @table)) == 20

    fresh = live_exchange(0)
    push_live(view, :http_exchanges, [{:new_exchange, fresh}])

    rows = visible_row_ids(view, @table)
    assert length(rows) == 20
    assert hd(rows) == fresh.id
    assert List.last(rows) == Enum.at(listed, 1).id
    refute hd(listed).id in rows
  end

  test "the empty state survives more live rows than a page holds", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    for i <- 1..25 do
      push_live(view, :http_exchanges, [{:new_exchange, live_exchange(i)}])
    end

    assert length(visible_row_ids(view, @table)) == 20
    assert has_element?(view, "#{@table}-empty")
  end

  test "the empty state is not a child of the stream container", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    refute has_element?(view, "#{@table} > #{@table}-empty")
    assert has_element?(view, "#{@table}-empty")
  end
end
