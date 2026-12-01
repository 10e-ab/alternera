defmodule AlterneraProxy.Proxy.WebSocketMessageBufferTenantRowsTest do
  @moduledoc """
  The message buffer keeps a count of buffered rows per tenant beside the
  rows, for the watermark's tenant share. The producer counts a row up and
  the flusher counts it down when the row leaves the buffer; a count that
  only went up would hold a tenant for rows that landed long ago.
  """
  # async: false — the app-supervised buffer and its tables are global, and
  # the flusher has to reach the traffic database through a shared sandbox.
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 2]

  alias AlterneraProxy.Proxy.RecordingWatermark
  alias AlterneraProxy.Proxy.WebSocketMessageBuffer
  alias AlterneraProxy.TrafficRepo

  @tenant_rows :websocket_message_buffer_tenant_rows

  test "a tenant's count goes up with a buffered row and down when it lands" do
    tenant_id = Ecto.UUID.generate()

    # A row the drain leaves in place keeps the buffer from running empty,
    # which is when the counts are reset wholesale: the count has to come
    # down by the rows that landed.
    filler = {:filler, make_ref()}
    :ets.insert(:websocket_message_buffer, {filler, :filler})
    on_exit(fn -> :ets.delete(:websocket_message_buffer, filler) end)

    for n <- 1..3 do
      %{db_record: db_record, attrs: attrs} = message_record(tenant_id, "row #{n}")
      assert :ok = WebSocketMessageBuffer.record_message_async(db_record, attrs)
    end

    assert_eventually(
      fn ->
        assert TrafficRepo.one(
                 from(m in "websocket_messages",
                   where: m.tenant_id == type(^tenant_id, :binary_id),
                   select: count()
                 )
               ) == 3
      end,
      timeout: 5_000
    )

    assert_eventually(fn -> assert tenant_rows(tenant_id) == 0 end, timeout: 2_000)
  end

  defp tenant_rows(tenant_id) do
    RecordingWatermark.tenant_row_count(@tenant_rows, tenant_id)
  end

  defp message_record(tenant_id, preview) do
    id = Uniq.UUID.uuid7()
    session_db_id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    attrs = %{
      id: id,
      session_id: session_db_id,
      tenant_id: tenant_id,
      direction: "client_to_server",
      message_type: "text",
      payload_size: byte_size(preview),
      payload_preview: preview,
      sequence_number: 1,
      timestamp: now,
      opcode: 1,
      is_truncated: false,
      upstream_url: "ws://upstream.test/sock"
    }

    db_record = %{
      id: Ecto.UUID.dump!(id),
      session_id: Ecto.UUID.dump!(session_db_id),
      tenant_id: Ecto.UUID.dump!(tenant_id),
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: byte_size(preview),
      payload_preview: preview,
      payload_text: preview,
      payload_binary: nil,
      payload_file_path: nil,
      payload_storage_type: "inline_text",
      sequence_number: 1,
      timestamp: now,
      is_truncated: false,
      is_masked: false,
      is_compressed: false,
      is_fragmented: false,
      inserted_at: now,
      updated_at: now
    }

    %{attrs: attrs, db_record: db_record}
  end
end
