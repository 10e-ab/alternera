defmodule AlterneraProxyWeb.ProxyMonitor.WsMessagesTabBatchTrimTest do
  @moduledoc """
  A live batch inserts only the newest page's worth of messages.

  A stream's `limit` is applied by the client: the server renders and sends
  every insert, and the browser drops the rows past the limit on arrival. A
  burst of 100 messages used to send 100 rows (~124 KB) to show 20.

  The rows a test client ends up with are the same either way, so this reads
  what the LiveView actually sends: its pushes to the test's client proxy,
  traced, with the stream's inserts counted.

  A batch also arrives in no particular order — messages are recorded in the
  relay processes in parallel — so the batch here is shuffled, and the rows
  kept must be the newest by id with the newest on top.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @tab "/monitor?monitor_tab=websocket_messages"
  @page_size 20

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Batch Trim User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Mirrors AlterneraProxy.Proxy.WebSocketMessageBuffer's broadcast shape.
  defp message(n) do
    %{
      id: Uniq.UUID.uuid7(),
      session_id: Ecto.UUID.generate(),
      direction: "client_to_server",
      message_type: "text",
      payload_size: 10,
      payload_preview: "burst-#{n}",
      sequence_number: n,
      timestamp: DateTime.utc_now(),
      is_truncated: false,
      is_masked: false,
      is_compressed: false,
      is_fragmented: false,
      opcode: 1,
      session: %{upstream_url: "wss://chat.example.test/socket"}
    }
  end

  # Every stream insert the LiveView pushes while `fun` runs, as dom ids.
  #
  # Tied to LiveView's wire format: a stream diff lists each insert as
  # `[dom_id, at, limit, update_only]` (see `Phoenix.LiveView.LiveStream`),
  # and the regex below matches the dom id followed by `at`. If an upgrade
  # changes that shape it matches nothing, which the caller asserts against
  # before anything else.
  defp inserted_dom_ids(view, fun) do
    :erlang.trace(view.pid, true, [:send])
    fun.()
    # The monitor forwards a batch to the tab with `send_update/3`, a message
    # to itself queued while it handles the batch. The first call returns
    # once the batch is handled, the second once the forwarded update is.
    :sys.get_state(view.pid)
    :sys.get_state(view.pid)
    :erlang.trace(view.pid, false, [:send])

    collect_sends([])
    |> Enum.flat_map(fn msg ->
      ~r/"(ws_messages_stream-[0-9a-f-]+)",\s*-?\d+/
      |> Regex.scan(inspect(msg, limit: :infinity, printable_limit: :infinity))
      |> Enum.map(fn [_, id] -> id end)
    end)
    |> Enum.uniq()
  end

  defp collect_sends(acc) do
    receive do
      {:trace, _pid, :send, msg, _to} -> collect_sends([msg | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  test "a batch larger than a page sends only the newest page, newest on top",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)
    # "Newest" is by id, as the page loads (`sort(id: :desc)`). Ids made in
    # the same millisecond are not in generation order, so sort to know.
    messages = Enum.map(1..30, &message/1)
    by_id = Enum.sort_by(messages, & &1.id)

    ids =
      inserted_dom_ids(view, fn ->
        send(
          view.pid,
          {:stream_batch, :websocket_messages,
           %{
             messages: messages |> Enum.shuffle() |> Enum.map(&{:websocket_message_created, &1}),
             count: 30,
             dropped: 0
           }}
        )
      end)

    newest = by_id |> Enum.take(-@page_size) |> Enum.map(&"ws_messages_stream-#{&1.id}")

    assert ids != [],
           "no stream inserts found in the pushed diffs; if LiveView changed the " <>
             "[dom_id, at, limit, update_only] insert shape, update inserted_dom_ids/2"

    assert length(ids) == @page_size
    assert Enum.sort(ids) == Enum.sort(newest)

    html = render(view)
    [top, second] = by_id |> Enum.take(-2) |> Enum.reverse() |> Enum.map(& &1.payload_preview)
    # "burst-3" must not match "burst-30".
    [[{newest_pos, _}], [{next_pos, _}]] =
      Enum.map([top, second], &Regex.run(~r/#{&1}(?!\d)/, html, return: :index))

    assert newest_pos < next_pos
  end
end
