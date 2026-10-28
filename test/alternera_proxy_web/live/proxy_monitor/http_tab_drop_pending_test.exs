defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabDropPendingTest do
  @moduledoc """
  A pipeline's Configuration step can turn recording off for an exchange
  after its pending row was broadcast. No completion follows such an
  exchange, so `Streaming.Recording` sends `{:drop_pending_exchange, id}` on
  the same stream, and the HTTP tab removes the row — or, while the row is
  still held back by the tab's `@pending_defer_ms`, forgets it before it is
  ever inserted.

  Batches are sent to the view directly, as in `HttpTabPendingDeferTest`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.ProxyMonitor.HttpTab

  @url "https://drop-pending.example.test/v1/thing"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Drop Pending User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # UUIDv7: the tab's time range bounds the id itself (see
    # HttpTabPendingDeferTest).
    {:ok, conn: log_in_user(conn, user), request_id: Uniq.UUID.uuid7()}
  end

  defp send_batch(view, messages) do
    send(
      view.pid,
      {:stream_batch, :http_exchanges, %{messages: messages, count: length(messages), dropped: 0}}
    )

    render(view)
  end

  # The flush timer lands on the parent, which forwards it with send_update:
  # two round-trips once the sleep is over (see HttpTabPendingDeferTest).
  defp await_pending_flush(view) do
    Process.sleep(HttpTab.pending_defer_ms() + 150)
    render(view)
    render(view)
  end

  defp await_pending_row(view, id) do
    await_pending_flush(view)

    assert_eventually(
      fn ->
        render(view)
        assert has_element?(view, "#status-pending-#{id}")
      end,
      timeout: 2_000
    )
  end

  defp http_tab_assigns(view) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {HttpTab, "http-tab", assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  defp request(id) do
    %{
      id: id,
      method: "GET",
      url: @url,
      requested_at: DateTime.utc_now(),
      request_headers: %{},
      query_params: %{},
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1",
      pipelines_applied: true,
      applied_pipeline_ids: [],
      direction: :forward
    }
  end

  test "a drop after the pending row went out removes the row", %{conn: conn, request_id: id} do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    send_batch(view, [{:new_request, request(id)}])
    await_pending_row(view, id)
    assert MapSet.member?(http_tab_assigns(view).pending_ids, id)

    send_batch(view, [{:drop_pending_exchange, id}])

    refute has_element?(view, "#http-tab [data-row-id='#{id}']")
    refute MapSet.member?(http_tab_assigns(view).pending_ids, id)
  end

  test "a drop while the row is still deferred means it is never inserted", %{
    conn: conn,
    request_id: id
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    send_batch(view, [{:new_request, request(id)}])
    assert Map.has_key?(http_tab_assigns(view).deferred_pending, id)

    send_batch(view, [{:drop_pending_exchange, id}])
    refute Map.has_key?(http_tab_assigns(view).deferred_pending, id)

    await_pending_flush(view)

    refute has_element?(view, "#http-tab [data-row-id='#{id}']")
    refute MapSet.member?(http_tab_assigns(view).pending_ids, id)
  end

  test "a drop for an unknown id changes nothing", %{conn: conn, request_id: id} do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    send_batch(view, [{:new_request, request(id)}])
    await_pending_row(view, id)
    before = http_tab_assigns(view)

    send_batch(view, [{:drop_pending_exchange, Uniq.UUID.uuid7()}])

    after_drop = http_tab_assigns(view)
    assert after_drop.pending_ids == before.pending_ids
    assert after_drop.deferred_pending == before.deferred_pending
    assert has_element?(view, "#status-pending-#{id}")
  end
end
