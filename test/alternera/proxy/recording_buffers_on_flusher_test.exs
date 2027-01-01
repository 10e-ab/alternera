defmodule Alternera.Proxy.RecordingBuffersOnFlusherTest do
  @moduledoc """
  The WebSocket message, WebSocket session and test execution buffers are
  drained by `RecordingFlusher`. The loop itself is tested with the exchange
  buffer (`ExchangeBufferDrainTest`); these tests are that the three are on it:
  a row that arrives behind a slow chunk is written while that chunk runs.
  """
  # async: false — the rows go through the named, app-supervised buffers.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias Alternera.Proxy.RecordingAndCleanupSupervisor
  alias Alternera.Proxy.WebSocketMessageBuffer
  alias Alternera.Proxy.WebSocketRecorder
  alias Alternera.Proxy.WebSocketSessionBuffer
  alias Alternera.Testing.TestExecutionBuffer
  alias Alternera.TrafficRepo

  setup do
    for buffer <- [WebSocketMessageBuffer, WebSocketSessionBuffer, TestExecutionBuffer],
        do: buffer.flush()

    %{tenant: create_tenant(%{})}
  end

  test "WebSocket sessions are written behind a slow chunk", ctx do
    stop_first_insert([:alternera, :websocket_session_buffer, :insert])

    record_session(ctx.tenant)
    assert_receive {:stopped, task}, 5_000

    ids = for _ <- 1..3, do: record_session(ctx.tenant)
    assert_written("websocket_sessions", ids)
    assert_still_running(task)
  end

  test "WebSocket messages are written behind a slow chunk", ctx do
    session_id = record_session(ctx.tenant)
    assert_written("websocket_sessions", [session_id])
    stop_first_insert([:alternera, :websocket_message_buffer, :insert])

    record_message(ctx.tenant, session_id)
    assert_receive {:stopped, task}, 5_000

    ids = for _ <- 1..3, do: record_message(ctx.tenant, session_id)
    assert_written("websocket_messages", ids)
    assert_still_running(task)
  end

  test "test executions are written behind a slow chunk", ctx do
    test_pid = self()

    record_execution(ctx.tenant, fn _id, _data ->
      send(test_pid, {:stopped, self()})
      receive do: (:go_on -> :ok)
    end)

    assert_receive {:stopped, task}, 5_000

    for _ <- 1..3,
        do: record_execution(ctx.tenant, fn id, _data -> send(test_pid, {:landed, id}) end)

    ids = for _ <- 1..3, do: assert_receive({:landed, _id}, 5_000) |> elem(1)
    assert_written("test_executions", ids)
    assert_still_running(task)
  end

  # The upgrade's answer updates the session's row a few milliseconds later.
  test "a session that finds the buffer empty does not wait for the tick", ctx do
    :ok = Supervisor.terminate_child(RecordingAndCleanupSupervisor, WebSocketSessionBuffer)

    on_exit(fn ->
      Supervisor.restart_child(RecordingAndCleanupSupervisor, WebSocketSessionBuffer)
    end)

    {:ok, pid} = WebSocketSessionBuffer.start_link(flush_interval_ms: 60_000)
    # The flusher starts with a tick: let it pass.
    assert_eventually(
      fn -> assert Process.read_timer(:sys.get_state(pid).flush_timer) > 5_000 end,
      timeout: 2_000
    )

    id = record_session(ctx.tenant)
    assert_written("websocket_sessions", [id])
    GenServer.stop(pid)
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  # Stops the task of the first chunk after its insert, until `:go_on`.
  defp stop_first_insert(event) do
    test_pid = self()
    handler = "stop-first-#{System.unique_integer([:positive])}"
    first = :atomics.new(1, [])

    :telemetry.attach(
      handler,
      event,
      fn _event, _measurements, _meta, _config ->
        if :atomics.add_get(first, 1, 1) == 1 do
          send(test_pid, {:stopped, self()})
          receive do: (:go_on -> :ok)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp assert_still_running(task) do
    assert Process.alive?(task), "the slow chunk ended before the others were written"
    send(task, :go_on)
  end

  defp assert_written(table, ids) do
    dumped = Enum.map(ids, &Ecto.UUID.dump!/1)
    query = from(r in table, where: r.id in ^dumped, select: count())
    assert_eventually(fn -> assert TrafficRepo.one(query) == length(ids) end, timeout: 5_000)
  end

  defp record_session(tenant) do
    {:ok, %{id: id}} =
      WebSocketRecorder.record_session_buffered(%{
        session_id: "on-flusher-#{System.unique_integer([:positive])}",
        tenant_id: tenant.id,
        client_ip: "127.0.0.1",
        client_port: 12_345,
        upstream_url: "ws://upstream.test/sock",
        upstream_host: "upstream.test",
        upstream_port: 80,
        protocol: "ws"
      })

    id
  end

  defp record_message(tenant, session_id) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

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
        tenant_id: Ecto.UUID.dump!(tenant.id),
        payload_text: "hello",
        payload_storage_type: "inline_text",
        inserted_at: now,
        updated_at: now
      })

    attrs = Map.merge(attrs, %{id: id, session_id: session_id, tenant_id: tenant.id})
    :ok = WebSocketMessageBuffer.record_message_async(row, attrs)
    id
  end

  defp record_execution(tenant, broadcast_fn) do
    :ok =
      TestExecutionBuffer.record_async(
        %{
          test_id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          execution_type: "mock",
          execution_result: "success"
        },
        broadcast_fn
      )
  end
end
