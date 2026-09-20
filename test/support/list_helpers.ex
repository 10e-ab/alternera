defmodule ReactiveProxyWeb.ListHelpers do
  @moduledoc """
  Helpers for testing the filterable tables in the monitor, search, tests and
  rules pages.

  The point of these three helpers is that a filter test should assert on
  *which rows are visible*, not on whether the filter input kept the value
  that was typed into it. A value-only assertion passes while the rows on
  screen are wrong, which is the bug class these pages have shipped
  repeatedly: the DB query and the hand-written predicate used for live
  (broadcast) rows are written twice and drift apart.

    * `visible_row_ids/2` reads the rows actually rendered, in DOM order.
    * `push_live/3` injects a row the way `StreamBuffer` delivers it.
    * `settle_filters/2` waits out the server-side filter debounce.

  Rows are addressed through the `data-row-id` attribute that
  `ReactiveProxyWeb.ReactiveExpandableTable` already stamps on every row, so
  no production markup exists purely for the tests.
  """

  import ExUnit.Assertions
  import Phoenix.LiveViewTest

  @doc """
  Returns the `data-row-id` values rendered inside `container`, in DOM order.

  `container` is a CSS selector for the element wrapping the rows — the id
  given to `reactive_expandable_table`, e.g. `"#http-exchanges-stream"`.

  Prefer this over `assert html =~ "some-substring"`. A substring match
  cannot tell a visible row from one mentioned in an expanded panel, a
  tooltip or a JS payload, and it cannot see order at all.

      assert visible_row_ids(render(view), "#http-exchanges-stream") == [a.id, b.id]
  """
  def visible_row_ids(html, container) when is_binary(html) and is_binary(container) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{container} [data-row-id]")
    |> LazyHTML.attribute("data-row-id")
  end

  def visible_row_ids(view, container), do: visible_row_ids(render(view), container)

  @doc """
  Sends `messages` to `view` as one `StreamBuffer` batch of `stream_type`.

  This is how the proxy delivers live rows: the recorder hands messages to
  `ReactiveProxy.StreamBuffer`, which batches them and sends a single
  `{:stream_batch, stream_type, batch}` to each subscribed LiveView. Tests
  that call the tab's filter predicate directly instead will keep passing
  when the wiring around the predicate breaks, which is where the bug
  usually is.

  Returns after forcing a render, so the LiveView has processed the batch.

      push_live(view, :http_exchanges, [{:new_exchange, exchange}])
  """
  def push_live(view, stream_type, messages) when is_atom(stream_type) and is_list(messages) do
    send(
      view.pid,
      {:stream_batch, stream_type,
       %{
         messages: messages,
         count: length(messages),
         timestamp: System.system_time(:millisecond),
         dropped: 0
       }}
    )

    # Force a round-trip so the message is processed before the caller reads.
    render(view)
    view
  end

  @doc """
  Waits until the tab has finished re-querying after a filter change.

  Text filters are *meant* to be debounced server-side
  (`Process.send_after/3`, 300 ms), which would make a test that reads rows
  straight after `render_change/1` read the previous result set. The tab sets
  `:loading` for that window and the always-visible Refresh button shows it
  as a spinning icon, which is what this waits on.

  On the HTTP tab today the wait is a no-op, because the debounce never
  engages: `clearing_filter?/2` compares the tab's filter map against the
  form payload, the map carries a `row_limit` key that the form has no input
  for, so every change looks like a field being cleared and takes the
  immediate branch. Call this anyway — it costs one render when the debounce
  is off, and the tests will not start flaking on the day it is fixed.

  Filters apply to live rows immediately in either branch (`put_filters/2`
  runs before the timer is set), so `push_live/3` never needs this; only
  assertions that depend on the reloaded database query do.
  """
  def settle_filters(view, opts \\ []) do
    assert_eventually_no_spinner(view, Keyword.get(opts, :timeout, 3_000))
    view
  end

  defp assert_eventually_no_spinner(view, timeout) do
    ReactiveProxy.TestHelpers.assert_eventually(
      fn ->
        refute has_element?(view, ~s(button[aria-label="Refresh"] .animate-spin)),
               "filter debounce did not settle: the Refresh spinner is still showing"
      end,
      timeout: timeout
    )
  end
end
