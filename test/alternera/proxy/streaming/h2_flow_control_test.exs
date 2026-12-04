defmodule Alternera.Proxy.Streaming.H2FlowControlTest do
  @moduledoc """
  TDD Phase 3.2 (T009) — failing-first tests for the streaming H2 flow control.

  Adapted from `test/alternera/proxy/h2_flow_control_test.exs` onto the
  new `Streaming.*` namespace.

  Contract: `specs/023-streaming-proxy/contracts/h2-codec.md` — connection +
  per-stream window tracking, independent per side, WINDOW_UPDATE accounting.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H2FlowControl

  @default_init 65_535
  @max_window 2_147_483_647

  defp wup!(fc, stream_id, increment) do
    {:ok, fc} = H2FlowControl.apply_window_update(fc, stream_id, increment)
    fc
  end

  describe "new/1" do
    test "initializes connection-level send/recv windows to the RFC 7540 default" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv(fc, 1, div(@default_init, 2) + 1)
      assert {:ok, _increment} = H2FlowControl.window_update_to_send(fc, 0)
    end
  end

  describe "consume_send/3 — connection + per-stream tracking" do
    test "fails when no per-stream window is allocated for an unknown stream" do
      fc = H2FlowControl.new(@default_init)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 999, 1)
    end

    test "decrements both connection and per-stream windows for a known stream" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)

      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, 1000)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, @default_init)
    end

    test "returns :insufficient_window when the per-stream window is exhausted" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, 100)

      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, 100)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, 1)
    end

    test "returns :insufficient_window when the connection window is exhausted" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, 1_000_000)

      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, @default_init)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, 1)
    end
  end

  describe "apply_window_update/3" do
    test "stream_id 0 increments the connection-level send window" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)

      {:ok, fc} = H2FlowControl.consume_send(fc, 1, @default_init)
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

      assert {:ok, _fc} = H2FlowControl.consume_send(fc, 3, 5)
    end

    test "overflow > 2^31 - 1 returns :overflow per RFC 7540 §6.9" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @max_window - 1)
      assert {:error, :overflow} = H2FlowControl.apply_window_update(fc, 1, 2)
    end

    test "increment of 0 on a stream returns {:error, :zero_increment} instead of raising" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, 100)
      assert {:error, :zero_increment} = H2FlowControl.apply_window_update(fc, 1, 0)
    end

    test "increment of 0 on the connection (stream_id 0) returns {:error, :zero_increment}" do
      fc = H2FlowControl.new(@default_init)
      assert {:error, :zero_increment} = H2FlowControl.apply_window_update(fc, 0, 0)
    end

    test "increment of 0 on an unknown stream still returns {:error, :zero_increment}" do
      fc = H2FlowControl.new(@default_init)
      assert {:error, :zero_increment} = H2FlowControl.apply_window_update(fc, 999, 0)
    end
  end

  describe "record_recv/3" do
    test "decrements both connection-level and per-stream recv windows" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv(fc, 1, @default_init)

      assert {:ok, increment} = H2FlowControl.window_update_to_send(fc, 0)
      assert increment > 0
    end

    test "flow control window drained correctly on full-window receive" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv(fc, 1, @default_init)

      # We received exactly the window size; we owe a WINDOW_UPDATE for the
      # full default window so the peer can send more.
      assert {:ok, inc} = H2FlowControl.window_update_to_send(fc, 0)
      assert inc >= div(@default_init, 2)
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

  describe "new/2 — local (our-side advertised) initial window" do
    test "stream recv bookkeeping starts from OUR advertised value, not the peer's" do
      # Peer advertised 100 (sizes our SEND windows); we advertised 4 MiB
      # (sizes our per-stream RECV windows).
      fc = H2FlowControl.new(100, 4_194_304)
      fc = H2FlowControl.record_recv(fc, 1, 1_000)

      assert fc.stream_recv[1] == 4_194_304 - 1_000
    end

    test "defaults the local initial window to the RFC default when omitted" do
      fc = H2FlowControl.new(1_048_576)
      fc = H2FlowControl.record_recv(fc, 1, 1_000)

      # NOT 1_048_576 - 1_000 — the peer's value must not leak into our side.
      assert fc.stream_recv[1] == 65_535 - 1_000
    end

    test "WINDOW_UPDATE crediting threshold is unaffected by a large local window" do
      fc = H2FlowControl.new(65_535, 4_194_304)
      fc = H2FlowControl.record_recv(fc, 1, div(65_535, 2) + 1)

      # Crediting still fires at half the RFC default drained — a 4 MiB
      # advertised window must not push the threshold out to 2 MiB.
      assert {:ok, _inc} = H2FlowControl.window_update_to_send(fc, 1)
      assert {:ok, _inc} = H2FlowControl.window_update_to_send(fc, 0)
    end
  end

  describe "pace_connection_credit/2" do
    test "moves the connection threshold to a thirty-second of the window given" do
      fc =
        65_535 |> H2FlowControl.new(4_194_304) |> H2FlowControl.pace_connection_credit(4_194_304)

      at_threshold = H2FlowControl.record_recv(fc, 1, 131_072)

      assert H2FlowControl.window_update_to_send(at_threshold, 0) == :no_update_needed

      past_threshold = H2FlowControl.record_recv(at_threshold, 1, 1)
      assert {:ok, 131_073} = H2FlowControl.window_update_to_send(past_threshold, 0)
    end

    test "leaves the stream threshold where it was" do
      fc =
        65_535 |> H2FlowControl.new(4_194_304) |> H2FlowControl.pace_connection_credit(4_194_304)

      assert {:ok, 32_768} =
               fc
               |> H2FlowControl.record_recv(1, 32_768)
               |> H2FlowControl.window_update_to_send(1)
    end

    test "never goes below half the RFC default" do
      fc = 65_535 |> H2FlowControl.new(65_535) |> H2FlowControl.pace_connection_credit(65_535)

      assert fc |> H2FlowControl.record_recv(1, 32_767) |> H2FlowControl.window_update_to_send(0) ==
               :no_update_needed

      assert {:ok, 32_768} =
               fc
               |> H2FlowControl.record_recv(1, 32_768)
               |> H2FlowControl.window_update_to_send(0)
    end
  end

  describe "pace_stream_credit/1" do
    test "moves the stream threshold to a thirty-second of the window we advertised" do
      fc = 65_535 |> H2FlowControl.new(4_194_304) |> H2FlowControl.pace_stream_credit()
      at_threshold = H2FlowControl.record_recv(fc, 1, 131_072)

      assert H2FlowControl.window_update_to_send(at_threshold, 1) == :no_update_needed

      past_threshold = H2FlowControl.record_recv(at_threshold, 1, 1)
      assert {:ok, 131_073} = H2FlowControl.window_update_to_send(past_threshold, 1)
    end

    test "leaves the connection threshold where it was" do
      fc = 65_535 |> H2FlowControl.new(4_194_304) |> H2FlowControl.pace_stream_credit()

      assert {:ok, 32_768} =
               fc
               |> H2FlowControl.record_recv(1, 32_768)
               |> H2FlowControl.window_update_to_send(0)
    end

    test "follows OUR window, not the peer's" do
      fc =
        65_535
        |> H2FlowControl.new(65_535)
        |> H2FlowControl.pace_stream_credit()
        |> H2FlowControl.apply_settings(%{initial_window_size: 1_048_576})
        |> H2FlowControl.record_recv(1, 32_768)

      assert {:ok, 32_768} = H2FlowControl.window_update_to_send(fc, 1)
    end

    test "stays at half the RFC default for a small window" do
      fc = 65_535 |> H2FlowControl.new(131_070) |> H2FlowControl.pace_stream_credit()

      assert fc
             |> H2FlowControl.record_recv(1, 32_767)
             |> H2FlowControl.window_update_to_send(1) == :no_update_needed

      assert {:ok, 32_768} =
               fc
               |> H2FlowControl.record_recv(1, 32_768)
               |> H2FlowControl.window_update_to_send(1)
    end
  end

  describe "credit-on-ack (record_recv_unacked/3 + ack_recv/3 + credit_unacked_on_release/2)" do
    test "unacked bytes shrink the recv windows but do NOT advance WINDOW_UPDATE accounting" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv_unacked(fc, 1, @default_init)

      # Recv windows consumed…
      assert fc.connection_recv == 0
      assert fc.stream_recv[1] == 0

      # …but no credit owed until the consumer acks.
      assert H2FlowControl.window_update_to_send(fc, 0) == :no_update_needed
      assert H2FlowControl.window_update_to_send(fc, 1) == :no_update_needed
    end

    test "ack moves bytes into the drained accounting (stream + connection)" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv_unacked(fc, 1, 40_000)
      fc = H2FlowControl.ack_recv(fc, 1, 40_000)

      assert {:ok, 40_000} = H2FlowControl.window_update_to_send(fc, 0)
      assert {:ok, 40_000} = H2FlowControl.window_update_to_send(fc, 1)
    end

    test "ack is clamped to the stream's outstanding unacked count" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv_unacked(fc, 1, 10_000)
      fc = H2FlowControl.ack_recv(fc, 1, 50_000)

      # Only 10_000 were outstanding — a duplicate/over-ack cannot inflate
      # the credit.
      assert fc.connection_drained == 10_000
      assert fc.connection_unacked == 0
    end

    test "ack for an unknown (released) stream is a no-op" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.ack_recv(fc, 99, 1_000)

      assert fc.connection_drained == 0
    end

    test "release credits the connection accounting for unacked bytes; late ack no-ops" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv_unacked(fc, 1, 20_000)
      fc = H2FlowControl.credit_unacked_on_release(fc, 1)

      # 20_000 < threshold (32_767) — no update owed yet…
      assert H2FlowControl.window_update_to_send(fc, 0) == :no_update_needed

      # …but acked traffic on ANOTHER stream tops the connection past it,
      # carrying the released stream's credited bytes with it.
      fc = H2FlowControl.record_recv_unacked(fc, 3, 15_000)
      fc = H2FlowControl.ack_recv(fc, 3, 15_000)
      assert {:ok, 35_000} = H2FlowControl.window_update_to_send(fc, 0)
      assert H2FlowControl.window_update_to_send(fc, 3) == :no_update_needed

      # A late ack for the released stream cannot double-credit.
      fc2 = H2FlowControl.ack_recv(fc, 1, 20_000)
      assert fc2.connection_drained == fc.connection_drained
    end

    test "record_recv_orphan/2 credits the connection without stream bookkeeping" do
      fc = H2FlowControl.new(@default_init)
      fc = H2FlowControl.record_recv_orphan(fc, 40_000)

      assert {:ok, 40_000} = H2FlowControl.window_update_to_send(fc, 0)
      assert fc.stream_recv == %{}
      assert fc.stream_drained == %{}
    end
  end

  describe "apply_settings/2" do
    test "INITIAL_WINDOW_SIZE adjusts existing per-stream send windows by the delta (RFC 7540 §6.5.2)" do
      fc =
        H2FlowControl.new(@default_init)
        |> wup!(1, @default_init)
        |> wup!(3, @default_init)

      fc = H2FlowControl.apply_settings(fc, %{initial_window_size: 32_768})

      assert {:ok, fc} = H2FlowControl.consume_send(fc, 1, 32_768)
      assert {:error, :insufficient_window} = H2FlowControl.consume_send(fc, 1, 1)
    end
  end

  describe "consume_connection_send/2 — synthetic (mock/refusal) DATA accounting" do
    test "debits only the connection-level send window, leaving per-stream windows untouched" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)

      fc = H2FlowControl.consume_connection_send(fc, 1000)

      # per-stream window for stream 1 is unchanged (mock had no per-stream window)
      assert H2FlowControl.available_send(fc, 1) == @default_init - 1000
      # a fresh stream sees the reduced connection window as its ceiling
      fc2 = wup!(fc, 3, @default_init)
      assert H2FlowControl.available_send(fc2, 3) == @default_init - 1000
    end

    test "prevents WINDOW_UPDATE from inflating the connection window above its true value" do
      # Simulate: we send 1000 bytes of mock DATA (debit), the client credits
      # them back (WINDOW_UPDATE 0, +1000). Net must be the original window, not
      # original + 1000. Without the debit, the credit would inflate it.
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)

      debited = H2FlowControl.consume_connection_send(fc, 1000)
      assert H2FlowControl.available_send(debited, 1) == @default_init - 1000

      credited = wup!(debited, 0, 1000)
      # connection window back to the RFC default (not inflated to default+1000)
      assert H2FlowControl.available_send(credited, 1) == @default_init
    end
  end

  # The clamp `try_send_data_chunks/4` sizes a DATA frame with (F19). The
  # function predates that caller — it was added for synthetic-response
  # accounting — so these pin the two directions the DATA path depends on.
  describe "available_send/2 — the DATA-path send clamp" do
    test "the per-stream window is the ceiling when it is the smaller of the two" do
      # stream 1 opened with a 10-byte window; the connection is at the default
      fc = H2FlowControl.new(10) |> wup!(1, 10)

      assert H2FlowControl.available_send(fc, 1) == 10
    end

    test "the connection window is the ceiling when it is the smaller of the two" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)
      fc = H2FlowControl.consume_connection_send(fc, @default_init - 7)

      assert H2FlowControl.available_send(fc, 1) == 7
    end

    test "an untracked stream has nothing available (the caller must queue, not send 0 bytes)" do
      fc = H2FlowControl.new(@default_init)

      assert H2FlowControl.available_send(fc, 99) == 0
    end

    test "a connection window driven negative by synthetic DATA floors at 0" do
      fc = H2FlowControl.new(@default_init) |> wup!(1, @default_init)
      fc = H2FlowControl.consume_connection_send(fc, @default_init + 100)

      assert H2FlowControl.available_send(fc, 1) == 0
    end
  end

  # The receive windows are what the PEER may still send: the advertised
  # initial size, less the DATA that arrived, plus every WINDOW_UPDATE that
  # went out. A peer that honours them never takes one below zero.
  describe "check_recv/3 — DATA against the windows the peer was given" do
    test "a stream takes its advertised window and not one byte more" do
      fc =
        H2FlowControl.new(@default_init, 100_000) |> H2FlowControl.grow_connection_recv(1_000_000)

      assert :ok = H2FlowControl.check_recv(fc, 1, 100_000)
      assert {:error, :stream_window} = H2FlowControl.check_recv(fc, 1, 100_001)

      fc = H2FlowControl.record_recv_unacked(fc, 1, 60_000)

      assert :ok = H2FlowControl.check_recv(fc, 1, 40_000)
      assert {:error, :stream_window} = H2FlowControl.check_recv(fc, 1, 40_001)
    end

    test "the connection takes the RFC default until it is grown" do
      fc = H2FlowControl.new(@default_init, 1_000_000)

      assert :ok = H2FlowControl.check_recv(fc, 1, @default_init)
      assert {:error, :connection_window} = H2FlowControl.check_recv(fc, 1, @default_init + 1)

      fc = H2FlowControl.grow_connection_recv(fc, 10)

      assert :ok = H2FlowControl.check_recv(fc, 1, @default_init + 10)
    end

    test "the connection is the sum of every stream's DATA" do
      fc =
        H2FlowControl.new(@default_init, @default_init)
        |> H2FlowControl.record_recv_unacked(1, 40_000)

      assert :ok = H2FlowControl.check_recv(fc, 3, 25_535)
      assert {:error, :connection_window} = H2FlowControl.check_recv(fc, 3, 25_536)
    end

    test "stream 0 asks about the connection alone" do
      fc = H2FlowControl.new(@default_init, 10)

      assert :ok = H2FlowControl.check_recv(fc, 0, @default_init)
      assert {:error, :connection_window} = H2FlowControl.check_recv(fc, 0, @default_init + 1)
    end
  end

  describe "window_update_sent/3" do
    test "gives the peer back what the WINDOW_UPDATE carried, at that level only" do
      fc =
        H2FlowControl.new(@default_init, @default_init)
        |> H2FlowControl.grow_connection_recv(20_000)
        |> H2FlowControl.record_recv(1, 40_000)

      # 25,535 left on the stream, 45,535 on the connection.
      assert {:error, :stream_window} = H2FlowControl.check_recv(fc, 1, 30_000)
      assert {:ok, 40_000} = H2FlowControl.window_update_to_send(fc, 1)

      fc = H2FlowControl.window_update_sent(fc, 1, 40_000)

      assert :no_update_needed = H2FlowControl.window_update_to_send(fc, 1)
      # The stream is whole again; the connection is still 40,000 down.
      assert :ok = H2FlowControl.check_recv(fc, 1, 30_000)
      assert {:error, :connection_window} = H2FlowControl.check_recv(fc, 1, 50_000)

      assert {:ok, 40_000} = H2FlowControl.window_update_to_send(fc, 0)
      fc = H2FlowControl.window_update_sent(fc, 0, 40_000)

      assert :no_update_needed = H2FlowControl.window_update_to_send(fc, 0)
      assert :ok = H2FlowControl.check_recv(fc, 1, @default_init)
    end

    test "a peer that waits for its credit can send without end" do
      fc = H2FlowControl.new(@default_init, @default_init)

      fc =
        Enum.reduce(1..100, fc, fn _, fc ->
          assert :ok = H2FlowControl.check_recv(fc, 1, 40_000)
          fc = H2FlowControl.record_recv(fc, 1, 40_000)

          fc = H2FlowControl.window_update_sent(fc, 0, 40_000)
          H2FlowControl.window_update_sent(fc, 1, 40_000)
        end)

      assert :ok = H2FlowControl.check_recv(fc, 1, @default_init)
    end
  end
end
