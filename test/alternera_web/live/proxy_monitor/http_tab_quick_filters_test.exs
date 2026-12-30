defmodule AlterneraWeb.ProxyMonitor.HttpTabQuickFiltersTest do
  @moduledoc """
  The HTTP list's quick filters in the sidebar: each sets the Status filter,
  says how many rows it leaves whatever is picked, and **In progress** lists
  the requests that wait for their answer, which only the page knows of.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.ListFixtures
  import Alternera.TestHelpers

  alias AlterneraWeb.ProxyMonitor.HttpTab

  @moduletag capture_log: true

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp open(conn, path \\ "/monitor") do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  defp count(view, kind, n),
    do:
      assert_eventually(fn ->
        assert has_element?(view, "#monitor-quick-#{kind} .tabular-nums", ~r/^\s*#{n}\s*$/)
      end)

  defp pick(view, kind) do
    view |> element("#monitor-quick-#{kind}") |> render_click()
    render_async(view, 5_000)
  end

  defp row?(view, id), do: has_element?(view, "#http-tab [data-row-id='#{id}']")

  defp batch(view, messages) do
    send(
      view.pid,
      {:stream_batch, :http_exchanges, %{messages: messages, count: length(messages), dropped: 0}}
    )

    render(view)
  end

  defp request(id, attrs \\ %{}) do
    Map.merge(
      %{
        id: id,
        method: "GET",
        url: "https://slow.example.test/v1/thing",
        requested_at: DateTime.utc_now(),
        request_headers: %{},
        query_params: %{},
        client_ip: "127.0.0.1",
        client_protocol: "HTTP/1.1",
        pipelines_applied: false,
        applied_pipeline_ids: [],
        direction: :forward
      },
      attrs
    )
  end

  defp completed(id) do
    request(id, %{
      status_code: 200,
      response_time_us: 1000,
      upstream_protocol: "HTTP/1.1",
      response_headers: %{},
      request_body_preview: nil,
      response_body_preview: nil,
      request_body_size: 0,
      response_body_size: 20,
      responded_at: DateTime.utc_now()
    })
  end

  defp await_pending(view, id) do
    Process.sleep(HttpTab.pending_defer_ms())
    assert_eventually(fn -> assert has_element?(view, "#status-pending-#{id}") end)
  end

  test "each narrows the list by status and keeps every count", ctx do
    ok = create_http_exchange(ctx.tenant, %{status_code: 200})
    missing = create_http_exchange(ctx.tenant, %{status_code: 404})
    broken = create_http_exchange(ctx.tenant, %{status_code: 503})

    view = open(ctx.conn)
    count(view, "all", 3)
    assert has_element?(view, ~s(#monitor-quick-all[aria-pressed="true"]))

    pick(view, "client_errors")
    assert has_element?(view, ~s(#monitor-quick-client_errors[aria-pressed="true"]))
    assert row?(view, missing.id)
    refute row?(view, ok.id)
    refute row?(view, broken.id)
    count(view, "all", 3)
    count(view, "server_errors", 1)

    pick(view, "server_errors")
    assert row?(view, broken.id)
    refute row?(view, missing.id)

    pick(view, "all")
    assert row?(view, ok.id)
    assert row?(view, broken.id)
  end

  test "a status typed in the filter is no quick filter", ctx do
    view = open(ctx.conn, "/monitor?status=404")
    refute has_element?(view, ~s(.alternera-quick-filters [aria-pressed="true"]))

    view = open(ctx.conn, "/monitor?status=5xx")
    assert has_element?(view, ~s(#monitor-quick-server_errors[aria-pressed="true"]))
  end

  test "In progress lists the requests without an answer, until they have one", ctx do
    done = create_http_exchange(ctx.tenant, %{status_code: 200})
    id = Uniq.UUID.uuid7()

    view = open(ctx.conn)
    batch(view, [{:new_request, request(id)}])
    await_pending(view, id)
    count(view, "in_progress", 1)

    pick(view, "in_progress")
    assert row?(view, id)
    refute row?(view, done.id)

    batch(view, [{:new_exchange, completed(id)}])
    assert_eventually(fn -> refute row?(view, id) end)
    count(view, "in_progress", 0)
  end

  test "a request without an answer is no server error", ctx do
    id = Uniq.UUID.uuid7()
    view = open(ctx.conn, "/monitor?status=5xx")
    batch(view, [{:new_request, request(id)}])
    Process.sleep(HttpTab.pending_defer_ms() + 150)
    render(view)
    refute row?(view, id)
    count(view, "in_progress", 1)
  end

  test "the other tabs have none", ctx do
    view = open(ctx.conn, "/monitor?monitor_tab=connections")
    refute has_element?(view, "#monitor-quick")
  end
end
