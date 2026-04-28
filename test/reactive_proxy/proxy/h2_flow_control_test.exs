defmodule ReactiveProxy.Proxy.H2FlowControlTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.H2FlowControl

  @default_init 65_535
  @max_window 2_147_483_647

  # Convenience: chainable WINDOW_UPDATE that asserts no overflow on the way.
  defp wup!(fc, stream_id, increment) do
    {:ok, fc} = H2FlowControl.apply_window_update(fc, stream_id, increment)
    fc
  end

  describe "new/1" do
    test "initializes connection-level send/recv windows to the RFC 7540 default" do
      fc = H2FlowControl.new(@default_init)

      # Drain just over half the recv window (32_768 bytes); a WINDOW_UPDATE
      # is now owed at the connection level per the half-window threshold.
      fc = H2FlowControl.record_recv(fc, 1, div(@default_init, 2) + 1)
      assert {:ok, _increment} = H2FlowControl.window_update_to_send(fc, 0)
    end
  end

  describe "consume_send/3" do
    test "fails when no per-stream window is allocated for an unknown stream" do
      fc = H2FlowControl.new(@default_init)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 999, 1)
    end

    test "decrements both connection and per-stream windows for a known stream" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)

      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, 1000)
      # After consuming 1000 bytes from connection (initial @default_init),
      # sending another @default_init bytes would exceed it.
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, @default_init)
    end

    test "returns :insufficient_window when the per-stream window is exhausted" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, 100)

      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, 100)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, 1)
    end

    test "returns :insufficient_window when the connection window is exhausted" do
      # Stream 1 has a huge window; consume_send should still be capped by
      # the connection-level window.
      fc = H2FlowControl.new(@default_init) |> wup!(1, 1_000_000)

      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, @default_init)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, 1)
    end
  end

  describe "apply_window_update/3" do
    test "stream_id 0 increments the connection-level send window" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)

      {:ok, fc} = H2FlowControl.consume_send(fc, 1, @default_init)

      # After exhausting the connection window, the per-stream window is also
      # 0; we need to top BOTH up before the next send can succeed.
      fc = wup!(fc, 0, 1000) |> wup!(1, 1000)
      assert {:ok, _fc} = H2FlowControl.consume_send(fc, 1, 1000)
    end

    test "stream_id > 0 increments only that stream's send window" do
      fc =
        H2FlowControl.new(@default_init)
        |> wup!(1, 10)
        |> wup!(3, 10)

      {:ok, fc} = H2FlowControl.consume_send(fc, 1, 10)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, 1)

      # Stream 3 still has its own window.
      assert {:ok, _fc} = H2FlowControl.consume_send(fc, 3, 5)
    end

    test "overflow > 2^31 - 1 returns :overflow per RFC 7540 §6.9" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @max_window - 1)

      # Per-stream window is now @max_window - 1. A further increment of 2
      # would overflow.
      assert {:error, :overflow} = H2FlowControl.apply_window_update(fc, 1, 2)
    end
  end

  describe "record_recv/3" do
    test "decrements both connection-level and per-stream recv windows" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv(fc, 1, @default_init)

      # After consuming the entire connection recv window, an update is owed.
      assert {:ok, increment} = H2FlowControl.window_update_to_send(fc, 0)
      assert increment > 0
    end
  end

  describe "window_update_to_send/2" do
    test "returns :no_update_needed when no bytes have been recorded yet" do
      fc = H2FlowControl.new(@default_init)
      assert H2FlowControl.window_update_to_send(fc, 0) == :no_update_needed
    end

    test "returns {:ok, increment} when drained bytes exceed half the recv window" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv(fc, 1, div(@default_init, 2) + 1)

      assert {:ok, _increment} = H2FlowControl.window_update_to_send(fc, 0)
    end
  end

  describe "apply_settings/2" do
    test "INITIAL_WINDOW_SIZE adjusts existing per-stream send windows by the delta (RFC 7540 §6.5.2)" do
      # Seed two streams' send windows at the default initial value (65535).
      fc =
        H2FlowControl.new(@default_init)
        |> wup!(1, @default_init)
        |> wup!(3, @default_init)

      # Apply settings changing INITIAL_WINDOW_SIZE from 65535 → 32768.
      # Per RFC 7540 §6.5.2, each existing stream's send window adjusts by
      # the delta (-32767).
      fc = H2FlowControl.apply_settings(fc, %{initial_window_size: 32_768})

      # Stream 1's window: 65535 + (-32767) = 32768. Consuming exactly that
      # succeeds; one more byte fails.
      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, 32_768)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, 1)
    end
  end
end
