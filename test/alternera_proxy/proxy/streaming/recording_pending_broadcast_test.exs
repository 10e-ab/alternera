defmodule AlterneraProxy.Proxy.Streaming.RecordingPendingBroadcastTest do
  @moduledoc """
  The monitor's HTTP tab shows a row the moment a request arrives and fills in
  the response when it lands. That depends on a `{:new_request, _}` broadcast,
  which only `HttpExchangeRecorder.broadcast_request/5` ever produced — and its
  surviving callers are CONNECT's two failure branches. Once the streaming path
  became the only forwarding path, nothing broadcast it, so rows appeared only
  once the whole exchange had completed.

  `Recording.emit_pending/2` restores the broadcast on the streaming path.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.RateLimiting.RateLimitChecker
  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.StreamTypes

  setup do
    {:ok, pid} = StreamBuffer.start_test_instance(self())

    on_exit(fn ->
      try do
        if Process.alive?(pid), do: GenServer.stop(pid, :normal, 100)
      catch
        :exit, _ -> :ok
      end
    end)

    tenant = create_tenant(%{})
    stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))
    StreamBuffer.subscribe([stream], self())

    %{tenant: tenant, stream: stream}
  end

  defp acc(opts \\ []) do
    Recording.start_stream(
      Keyword.merge(
        [
          record_id: Uniq.UUID.uuid7(),
          request_headers: [
            {":method", "POST"},
            {":scheme", "https"},
            {":authority", "upstream.test"},
            {":path", "/orders?token=abc&page=2"},
            {"Authorization", "Bearer secret"},
            {"Accept", "application/json"}
          ]
        ],
        opts
      )
    )
  end

  defp await_pending(stream) do
    assert_receive {:stream_batch, ^stream, batch}, 2_000

    Enum.find_value(batch.messages, fn
      {:new_request, req} -> req
      _ -> nil
    end)
  end

  test "broadcasts the request before any response exists", %{tenant: t, stream: stream} do
    acc = acc()

    assert :ok =
             Recording.emit_pending(acc, %{
               tenant_id: t.id,
               client_ip: "10.0.0.9",
               client_protocol: "HTTP/1.1"
             })

    pending = await_pending(stream)

    assert pending.id == acc.record_id
    assert pending.method == "POST"
    assert pending.url == "https://upstream.test/orders"
    assert pending.requested_at == acc.started_at
    assert pending.client_ip == "10.0.0.9"
    assert pending.client_protocol == "HTTP/1.1"
    assert pending.tenant_id == t.id
    assert pending.direction == :forward
    assert pending.query_params == %{"token" => "abc", "page" => "2"}

    # Header keys keep their original casing (the recorded row does too), so the
    # tab's filters see the same shape either side of the swap.
    assert pending.request_headers["Accept"] == "application/json"

    # No body has been read at this point — that is the whole point of
    # broadcasting here rather than at emit time.
    assert pending.request_body_preview == nil
  end

  test "the pending id is the id the completed exchange lands under", %{tenant: t, stream: stream} do
    acc = acc()
    ctx = %{tenant_id: t.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

    Recording.emit_pending(acc, ctx)
    pending = await_pending(stream)

    {:ok, view} =
      acc
      |> Recording.capture_response_headers([{":status", "200"}])
      |> Recording.emit(ctx)

    # Same id ⇒ the LiveView stream updates the pending row in place instead of
    # leaving it stranded above a duplicate completed row.
    assert view.id == pending.id
  end

  test "stamps reverse direction from the ctx", %{tenant: t, stream: stream} do
    site_id = Uniq.UUID.uuid7()

    Recording.emit_pending(acc(), %{
      tenant_id: t.id,
      client_ip: "127.0.0.1",
      direction: :reverse,
      reverse_site_id: site_id
    })

    assert await_pending(stream).direction == :reverse
  end

  test "re-broadcasting the same accumulator keeps one row", %{tenant: t, stream: stream} do
    acc = acc()
    ctx = %{tenant_id: t.id, client_ip: "127.0.0.1"}

    # A pool retry re-runs the codec's recording setup for the same request.
    Recording.emit_pending(acc, ctx)
    Recording.emit_pending(acc, ctx)

    ids = t |> pending_ids_through_sentinel(stream) |> Enum.uniq()

    assert ids == [acc.record_id]
  end

  describe "gating" do
    test "skips without a tenant", %{tenant: t, stream: stream} do
      assert :ok = Recording.emit_pending(acc(), %{tenant_id: nil})
      assert pending_ids_through_sentinel(t, stream) == []
    end

    test "skips when the accumulator has no id yet", %{tenant: t, stream: stream} do
      assert :ok = Recording.emit_pending(acc(record_id: nil), %{tenant_id: t.id})
      assert pending_ids_through_sentinel(t, stream) == []
    end

    test "skips a replay that opted out of recording", %{tenant: t, stream: stream} do
      assert :ok = Recording.emit_pending(acc(), %{tenant_id: t.id, record_exchange: false})
      assert pending_ids_through_sentinel(t, stream) == []
    end

    test "skips while recording is manually paused", %{tenant: t, stream: stream} do
      RateLimitChecker.manual_pause(t.id, :http)
      on_exit(fn -> RateLimitChecker.manual_resume(t.id, :http) end)

      assert :ok = Recording.emit_pending(acc(), %{tenant_id: t.id})

      # The sentinel has to get through, so it goes out after the resume.
      RateLimitChecker.manual_resume(t.id, :http)
      assert pending_ids_through_sentinel(t, stream) == []
    end

    test "does not consume rate-limit budget", %{tenant: t} do
      before = RateLimitChecker.get_current_stats(t.id, :http)

      Enum.each(1..5, fn _ -> Recording.emit_pending(acc(), %{tenant_id: t.id}) end)

      # `emit/2` owns the increment; a pending broadcast that also counted would
      # halve every tenant's effective recording budget.
      assert RateLimitChecker.get_current_stats(t.id, :http) == before
    end
  end

  # The ids of every pending broadcast on `stream` up to a sentinel one emitted
  # last, sentinel excluded. The buffer keeps order, so once the sentinel is in
  # everything emitted before it has been delivered too — a gated emit is
  # proven absent without waiting out a silence window.
  defp pending_ids_through_sentinel(t, stream) do
    sentinel = acc()
    Recording.emit_pending(sentinel, %{tenant_id: t.id, client_ip: "127.0.0.1"})
    collect_until(stream, sentinel.record_id, [])
  end

  defp collect_until(stream, sentinel_id, ids) do
    assert_receive {:stream_batch, ^stream, batch}, 2_000

    ids =
      ids ++
        Enum.flat_map(batch.messages, fn
          {:new_request, req} -> [req.id]
          _ -> []
        end)

    case Enum.split_while(ids, &(&1 != sentinel_id)) do
      {before, [_sentinel | _]} -> before
      {_, []} -> collect_until(stream, sentinel_id, ids)
    end
  end
end
