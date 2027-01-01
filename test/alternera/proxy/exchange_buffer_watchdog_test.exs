defmodule Alternera.Proxy.ExchangeBufferWatchdogTest do
  @moduledoc """
  The flusher's drain passes form a self-rescheduling chain (`:flush_tick`).
  When the chain stops (a dev node once showed it: the process alive, no
  restart, nothing logged, every row pending for good), the watchdog notices
  no pass ran, logs the stall at error level and starts the chain again —
  one chain, never two. A stray message is logged, not a crash.
  """
  # async: false — the flusher is a named singleton and the log capture is
  # global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.RecordingFlusher

  @watchdog_ms 100

  setup do
    # The suite logs nothing (`config :logger, level: :none`); this module's
    # warnings and errors are what the tests read.
    Logger.put_module_level(RecordingFlusher, :warning)
    on_exit(fn -> Logger.delete_module_level(RecordingFlusher) end)

    pid =
      start_supervised!({ExchangeBuffer, flush_interval: 10, watchdog_interval: @watchdog_ms})

    %{pid: pid}
  end

  # Stop the chain as it was found: no pending tick, state unchanged.
  defp stop_chain(pid) do
    :sys.replace_state(pid, fn state ->
      Process.cancel_timer(state.flush_timer)
      state
    end)

    # A tick already in the mailbox would restart it; let it run first.
    :sys.replace_state(pid, fn state ->
      Process.cancel_timer(state.flush_timer)
      state
    end)
  end

  defp pending_ticks(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    timer = :sys.get_state(pid).flush_timer
    Enum.count(messages, &(&1 == :flush_tick)) + if(Process.read_timer(timer), do: 1, else: 0)
  end

  test "a stopped chain is logged and started again", %{pid: pid} do
    stop_chain(pid)
    assert Process.read_timer(:sys.get_state(pid).flush_timer) == false

    stall = ExchangeBuffer.stall_after_ms(:sys.get_state(pid).config)

    # The stall threshold is three retry back-offs (3 s); rather than sit
    # through it, the last pass is dated that long ago, which is what a
    # stopped chain looks like to the watchdog once the time has passed.
    :sys.replace_state(pid, fn state ->
      %{state | last_tick_mono: System.monotonic_time(:millisecond) - stall}
    end)

    log =
      capture_log(fn ->
        Process.sleep(3 * @watchdog_ms)
        # The restarted chain keeps ticking.
        assert is_integer(Process.read_timer(:sys.get_state(pid).flush_timer)) or
                 pending_ticks(pid) == 1
      end)

    assert log =~ "[ExchangeBuffer] no drain pass for"
    assert log =~ "the flush chain had stopped; restarting it"
    assert Process.alive?(pid)
  end

  test "a running chain is left alone, and stays one chain", %{pid: pid} do
    log = capture_log(fn -> Process.sleep(3 * @watchdog_ms) end)

    refute log =~ "no drain pass"
    assert pending_ticks(pid) <= 1
  end

  test "an extra tick does not start a second chain", %{pid: pid} do
    send(pid, :flush_tick)
    send(pid, :flush_tick)
    Process.sleep(50)

    assert pending_ticks(pid) <= 1
  end

  test "a stray message is logged and the flusher keeps running", %{pid: pid} do
    log =
      capture_log(fn ->
        send(pid, {:EXIT, self(), :stray})
        send(pid, {make_ref(), :late_reply})
        Process.sleep(30)
      end)

    assert log =~ "[ExchangeBuffer] unexpected message ignored"
    assert Process.alive?(pid)
    assert Process.whereis(ExchangeBuffer) == pid
  end
end
