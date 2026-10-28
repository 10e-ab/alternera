defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabPendingDeferTest do
  @moduledoc """
  An exchange is broadcast twice — once when the request arrives, once when it
  completes — and streams keep no fingerprints, so the second insert re-renders
  the whole row even though 92.5% of it is byte-identical to the first.

  The HTTP tab therefore holds a request's pending row back briefly (its
  `@pending_defer_ms`). A row is inserted twice only when the exchange is still
  unfinished by then, which is exactly when a pending row is worth showing.

  The flush is driven by a timer the component asks the parent LiveView to send
  back. Each deferred row carries its own deadline, so triggering the message
  early does nothing by design — the tests that need a flushed row wait for the
  real timer.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.ProxyMonitor.HttpTab

  @url "https://defer.example.test/v1/thing"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Pending Defer User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {
      :ok,
      # UUIDv7, as `Uniq.UUID.uuid7()` produces in production. The tab's time
      # range is a bound on the id itself, so a v4 id sorts outside the window
      # and the row is never inserted.
      conn: log_in_user(conn, user), tenant: tenant, request_id: Uniq.UUID.uuid7()
    }
  end

  defp send_batch(view, messages) do
    send(
      view.pid,
      {:stream_batch, :http_exchanges, %{messages: messages, count: length(messages), dropped: 0}}
    )

    # Force a round-trip so the LiveView has processed the message.
    render(view)
  end

  # Waits for the component's own flush timer rather than poking the message:
  # each deferred row carries a deadline, so a flush triggered early correctly
  # does nothing. The timer lands on the parent, which forwards it to the
  # component with send_update, and that enqueues a further message — hence two
  # round-trips once the sleep is over.
  defp await_pending_flush(view) do
    Process.sleep(HttpTab.pending_defer_ms() + 150)
    render(view)
    render(view)
  end

  # `await_pending_flush/1` assumes the timer lands within its margin. On a
  # loaded runner it can land later than that — CI flaked here, asserting on a
  # pending row whose timer had not fired yet — so the tests that need the
  # flushed row wait for it instead of trusting the margin. Each attempt
  # round-trips twice, as the sleep does — `render/1` and then `has_element?/2`,
  # which is itself a synchronous call into the view, not a local check. Both
  # are needed: the parent handles the timer and calls send_update, which
  # enqueues behind the render already in its mailbox, so the component's new
  # state is only visible on the round-trip after that.
  defp await_pending_row(view, id, opts \\ []) do
    await_pending_flush(view)

    assert_eventually(
      fn ->
        render(view)
        assert has_element?(view, "#status-pending-#{id}")
      end,
      Keyword.put_new(opts, :timeout, 2_000)
    )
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
      pipelines_applied: false,
      applied_pipeline_ids: [],
      direction: :forward
    }
  end

  defp completed(id) do
    %{
      id: id,
      method: "GET",
      url: @url,
      status_code: 201,
      response_time_us: 1000,
      upstream_protocol: "HTTP/1.1",
      client_protocol: "HTTP/1.1",
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_body_preview: nil,
      response_body_preview: nil,
      request_body_size: 0,
      response_body_size: 20,
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now(),
      direction: :forward,
      pipelines_applied: false,
      applied_pipeline_ids: []
    }
  end

  test "a request is not rendered while its pending row is held back", %{
    conn: conn,
    request_id: id
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    send_batch(view, [{:new_request, request(id)}])

    refute has_element?(view, "#http-tab [data-row-id='#{id}']"),
           "the pending row should be deferred, not inserted immediately"
  end

  test "a completion arriving inside the window inserts the row once, already completed", %{
    conn: conn,
    request_id: id
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    # Separate batches: the same-batch case was already handled before the
    # deferral existed, so this is the path the deferral adds.
    send_batch(view, [{:new_request, request(id)}])
    send_batch(view, [{:new_exchange, completed(id)}])

    assert has_element?(view, "#http-tab [data-row-id='#{id}']")

    # The row went straight in completed: no pending badge for it, and flushing
    # afterwards must not resurrect one.
    refute has_element?(view, "#status-pending-#{id}")
    await_pending_flush(view)
    refute has_element?(view, "#status-pending-#{id}")
  end

  test "a request still running when the window expires gets its pending row", %{
    conn: conn,
    request_id: id
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    send_batch(view, [{:new_request, request(id)}])

    await_pending_row(view, id)

    assert has_element?(view, "#http-tab [data-row-id='#{id}']"),
           "an exchange still in flight after the window must show a pending row"

    assert has_element?(view, "#status-pending-#{id}")
  end

  test "a completion after the pending row was flushed updates it in place", %{
    conn: conn,
    request_id: id
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    send_batch(view, [{:new_request, request(id)}])
    await_pending_row(view, id)
    assert has_element?(view, "#status-pending-#{id}")

    send_batch(view, [{:new_exchange, completed(id)}])

    assert has_element?(view, "#http-tab [data-row-id='#{id}']")
    refute has_element?(view, "#status-pending-#{id}")
  end

  test "a request and its completion in one batch still insert once", %{
    conn: conn,
    request_id: id
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    send_batch(view, [{:new_request, request(id)}, {:new_exchange, completed(id)}])

    assert has_element?(view, "#http-tab [data-row-id='#{id}']")
    refute has_element?(view, "#status-pending-#{id}")
  end
end
