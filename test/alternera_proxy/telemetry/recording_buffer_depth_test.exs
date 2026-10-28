defmodule AlterneraProxy.Telemetry.RecordingBufferDepthTest do
  @moduledoc """
  Measure-first observability for the recording queues
  (docs/WS_RECORDER_DROP_RETHINK.md, L4) — the sampler must see queued
  rows and report high-water maxima, because these numbers decide whether
  watermark backpressure gets built at all.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Telemetry.RecordingBufferDepth

  test "sample/0 reflects rows sitting in a buffer table" do
    baseline = RecordingBufferDepth.sample()
    assert %{queued: q, mailbox: _} = baseline.websocket_message_buffer

    key = {:depth_test, System.unique_integer([:positive])}
    :ets.insert(:websocket_message_buffer, {key, :placeholder})

    on_exit(fn -> :ets.delete(:websocket_message_buffer, key) end)

    assert RecordingBufferDepth.sample().websocket_message_buffer.queued == q + 1
  end

  test "sample/0 covers every recording buffer" do
    snapshot = RecordingBufferDepth.sample()

    for label <- [
          :exchange_buffer,
          :websocket_message_buffer,
          :websocket_session_buffer,
          :test_execution_buffer
        ] do
      assert %{queued: queued, mailbox: mailbox} = snapshot[label]
      assert is_integer(queued) and queued >= 0
      assert is_integer(mailbox) and mailbox >= 0
    end
  end

  test "ticks emit depth telemetry and maxima track the high-water mark" do
    handler_id = "depth-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:alternera_proxy, :recording_buffer, :depth],
      fn _event, measurements, metadata, _ ->
        send(test_pid, {:depth_evt, metadata.buffer, measurements})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok = RecordingBufferDepth.reset()

    key = {:depth_test, System.unique_integer([:positive])}
    :ets.insert(:websocket_message_buffer, {key, :placeholder})
    on_exit(fn -> :ets.delete(:websocket_message_buffer, key) end)

    # Sampler ticks every second — wait for one that saw our row.
    assert_receive {:depth_evt, :websocket_message_buffer, %{queued: queued}} when queued >= 1,
                   3_000

    %{maxima: maxima} = RecordingBufferDepth.stats()
    assert maxima.websocket_message_buffer.queued >= 1
  end
end
