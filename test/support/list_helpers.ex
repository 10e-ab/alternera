defmodule AlterneraProxyWeb.ListHelpers do
  @moduledoc """
  Helpers for testing the filterable tables in the monitor, search, tests and
  pipelines pages.

  The point of these three helpers is that a filter test should assert on
  *which rows are visible*, not on whether the filter input kept the value
  that was typed into it. A value-only assertion passes while the rows on
  screen are wrong, which is the bug class these pages have shipped
  repeatedly: the DB query and the hand-written predicate used for live
  (broadcast) rows are written twice and drift apart.

    * `visible_row_ids/2` reads the rows actually rendered, in DOM order.
    * `push_live/3` injects a row the way `StreamBuffer` delivers it.
    * `settle_filters/2` waits out the server-side filter debounce.

  Rows are addressed through the `data-row-id` attribute that both table
  components stamp on every row — `AlterneraProxyWeb.AlterneraExpandableTable`
  and `alternera_simple_table` — so any list in the app reads the same way and
  no production markup exists purely for the tests.
  """

  import ExUnit.Assertions
  import Phoenix.LiveViewTest

  @doc """
  Returns the `data-row-id` values rendered inside `container`, in DOM order.

  `container` is a CSS selector for the element wrapping the rows — the id
  given to `alternera_expandable_table`, e.g. `"#http-exchanges-stream"`.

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

  # A PhoenixTest session on a LiveView page. Reads the whole view, not the
  # session's `within/3` scope: the rows are rarely inside the scoped form.
  def visible_row_ids(%PhoenixTest.Live{view: view}, container),
    do: visible_row_ids(view, container)

  def visible_row_ids(view, container), do: visible_row_ids(render(view), container)

  @doc """
  Waits until the rows in `container` are exactly `expected`, in order, and
  returns `subject`.

  For pages that fill their table asynchronously — search results arrive from
  a task after the event that asked for them returns, so the render right
  after a click is often still the old table. Accepts a view or a PhoenixTest
  session, like `visible_row_ids/2`.

      session |> click_button("Search") |> await_rows("#http-exchanges-stream", [a.id])
  """
  def await_rows(subject, container, expected, opts \\ []) do
    AlterneraProxy.TestHelpers.assert_eventually(
      fn -> assert visible_row_ids(subject, container) == expected end,
      timeout: Keyword.get(opts, :timeout, 5_000)
    )

    subject
  end

  @doc """
  Sends `messages` to `view` as one `StreamBuffer` batch of `stream_type`.

  This is how the proxy delivers live rows: the recorder hands messages to
  `AlterneraProxy.StreamBuffer`, which batches them and sends a single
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

  Text filters are debounced server-side (`Process.send_after/3`, 300 ms), so
  a test that reads the rows straight after `render_change/1` reads the
  *previous* result set. The tab carries `data-loading` on `#http-tab` while a
  reload is pending or in flight, which is what this waits on — note that it
  covers any reload, not only a debounced one, so it is a "the table has
  settled" signal rather than a "the debounce fired" one.

  Clearing a field skips the debounce and applies at once, so a test that
  only empties a filter does not need this.

  Filters apply to live rows immediately in either branch (`put_filters/2`
  runs before the timer is set), so `push_live/3` never needs this; only
  assertions that depend on the reloaded database query do.
  """
  def settle_filters(view, opts \\ []) do
    assert_eventually_no_spinner(view, Keyword.get(opts, :timeout, 3_000))
    view
  end

  defp assert_eventually_no_spinner(view, timeout) do
    AlterneraProxy.TestHelpers.assert_eventually(
      fn ->
        refute has_element?(view, ~s(#http-tab[data-loading])),
               "filter debounce did not settle: the tab is still loading"
      end,
      timeout: timeout
    )
  end
end
