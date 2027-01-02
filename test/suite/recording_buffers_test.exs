defmodule Alternera.RecordingBuffersTest do
  @moduledoc """
  `Alternera.RecordingBuffers.suspend/1`: no write of a buffer is going once it
  has answered, also not one in a task of the buffer's own.
  """
  # async: false — the node's recording buffers and the outage flag are global.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  alias Alternera.Proxy.WebSocketMessageBuffer
  alias Alternera.RecordingBuffers
  alias Alternera.TrafficRepo

  test "a write that is going when the buffers are suspended is waited for" do
    WebSocketMessageBuffer.flush()
    test = self()

    # The write waits for the connection this process has.
    holder =
      spawn_link(fn ->
        TrafficRepo.checkout(fn ->
          send(test, :held)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :held
    record_message()
    task = await_write_task()
    Process.send_after(holder, :release, 200)

    RecordingBuffers.suspend()
    refute Process.alive?(task)
  end

  defp await_write_task(tries \\ 200) do
    pid = Process.whereis(WebSocketMessageBuffer)

    case RecordingBuffers.write_tasks(pid) do
      [task | _] ->
        task

      [] when tries > 0 ->
        Process.sleep(10)
        await_write_task(tries - 1)
    end
  end

  defp record_message do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()
    tenant_id = Ecto.UUID.generate()
    session_id = Ecto.UUID.generate()

    attrs = %{
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: 5,
      payload_preview: "hello",
      sequence_number: 1,
      timestamp: now
    }

    row =
      Map.merge(attrs, %{
        id: Ecto.UUID.dump!(id),
        session_id: Ecto.UUID.dump!(session_id),
        tenant_id: Ecto.UUID.dump!(tenant_id),
        payload_text: "hello",
        payload_storage_type: "inline_text",
        inserted_at: now,
        updated_at: now
      })

    attrs = Map.merge(attrs, %{id: id, session_id: session_id, tenant_id: tenant_id})
    :ok = WebSocketMessageBuffer.record_message_async(row, attrs)
  end
end
