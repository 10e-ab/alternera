defmodule ReactiveProxy.Proxy.WebSocketFrameRecorderTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.WebSocketFrameRecorder

  # Reference implementation of RFC 6455 §5.3 masking: byte i of the
  # payload is XORed with byte (i mod 4) of the mask key. Used to pin
  # the optimized :crypto.exor-based unmask to byte-identical output.
  defp reference_unmask(data, <<m1, m2, m3, m4>>) do
    mask = {m1, m2, m3, m4}

    data
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {b, i} -> Bitwise.bxor(b, elem(mask, rem(i, 4))) end)
    |> :binary.list_to_bin()
  end

  describe "unmask/2" do
    test "RFC 6455 §5.7 example: 'Hello' masked with 0x37FA213D" do
      mask = <<0x37, 0xFA, 0x21, 0x3D>>
      masked = <<0x7F, 0x9F, 0x4D, 0x51, 0x58>>

      assert WebSocketFrameRecorder.unmask(masked, mask) == "Hello"
    end

    test "empty payload" do
      assert WebSocketFrameRecorder.unmask(<<>>, <<0xDE, 0xAD, 0xBE, 0xEF>>) == <<>>
    end

    test "masking is an involution: unmask(unmask(data)) == data" do
      mask = <<0x12, 0x34, 0x56, 0x78>>
      data = :crypto.strong_rand_bytes(1031)

      masked = WebSocketFrameRecorder.unmask(data, mask)
      assert WebSocketFrameRecorder.unmask(masked, mask) == data
    end

    test "byte-identical to the per-byte reference across lengths (incl. non-multiples of 4)" do
      # 0..9 covers the empty case, sub-mask lengths, exact multiples of 4,
      # and every rem(len, 4) residue; the larger sizes cover multi-copy
      # mask repetition with non-multiple-of-4 tails.
      for len <- Enum.to_list(0..9) ++ [127, 128, 1000, 1001, 65_537] do
        data = :crypto.strong_rand_bytes(len)
        mask = :crypto.strong_rand_bytes(4)

        assert WebSocketFrameRecorder.unmask(data, mask) == reference_unmask(data, mask),
               "unmask mismatch at payload length #{len} with mask #{inspect(mask)}"
      end
    end
  end

  describe "feed/2 (frame parsing uses unmask on masked frames)" do
    test "masked client frame parses without error and recorder stays alive" do
      mask = <<0x37, 0xFA, 0x21, 0x3D>>
      # FIN=1 text frame, mask bit set, len 5, RFC 6455 example bytes.
      frame = <<0x81, 0x85>> <> mask <> <<0x7F, 0x9F, 0x4D, 0x51, 0x58>>

      state =
        WebSocketFrameRecorder.new(
          "session-#{System.unique_integer([:positive])}",
          :client_to_server
        )
        |> WebSocketFrameRecorder.feed(frame)

      refute state.dead
      assert state.buffer == <<>>
    end
  end

  # W5.2 — recording byte caps. The recorder must flip `dead` (recording
  # stops, relay unaffected) instead of buffering toward attacker-controlled
  # sizes.
  describe "feed/2 byte caps (W5.2)" do
    defp new_recorder(opts \\ []) do
      WebSocketFrameRecorder.new(
        "session-#{System.unique_integer([:positive])}",
        :server_to_client,
        opts
      )
    end

    # Unmasked (server→client) data frame with an explicit 64-bit length field.
    defp frame_header_64(opcode, declared_len, fin \\ 1, rsv1 \\ 0) do
      <<fin::1, rsv1::1, 0::2, opcode::4, 0::1, 127::7, declared_len::64>>
    end

    defp text_frame(payload, fin, opcode, rsv1 \\ 0) do
      len = byte_size(payload)

      len_bytes =
        cond do
          len < 126 -> <<len::7>>
          len < 65_536 -> <<126::7, len::16>>
          true -> <<127::7, len::64>>
        end

      <<fin::1, rsv1::1, 0::2, opcode::4, 0::1, len_bytes::bitstring, payload::binary>>
    end

    test "frame declaring a payload over the cap enters skip mode instead of dying (L1.2)" do
      # Declares 32 MiB; only the 10 header bytes are ever fed — the cap must
      # trip on the DECLARED length, before any payload accumulates. The
      # message is SKIPPED (consumed without buffering); recording continues.
      header = frame_header_64(0x1, 32 * 1024 * 1024)

      state = WebSocketFrameRecorder.feed(new_recorder(), header)

      refute state.dead
      assert state.buffer == <<>>
      assert state.fragment == nil
      # Header consumed; the declared payload is discarded as it streams in.
      assert state.skip_remaining == 32 * 1024 * 1024

      # Skipped payload bytes never accumulate in the buffer.
      state = WebSocketFrameRecorder.feed(state, :binary.copy(<<0>>, 1024))
      assert state.skip_remaining == 32 * 1024 * 1024 - 1024
      assert state.buffer == <<>>
    end

    test "an oversized message is skipped and the next message parses normally (L1.2)" do
      oversized = text_frame(String.duplicate("x", 100), 1, 0x1)
      normal = text_frame("hello", 1, 0x1)

      state =
        new_recorder(max_message_bytes: 64)
        |> WebSocketFrameRecorder.feed(oversized <> normal)

      refute state.dead
      assert state.skip_remaining == 0
      assert state.buffer == <<>>
    end

    test "skip mode consumes an oversized message across chunk boundaries (L1.2)" do
      oversized = text_frame(String.duplicate("y", 200), 1, 0x1)
      normal = text_frame("ok", 1, 0x1)
      {first_chunk, second_chunk} = String.split_at(oversized, 50)

      state =
        new_recorder(max_message_bytes: 64)
        |> WebSocketFrameRecorder.feed(first_chunk)

      refute state.dead
      assert state.skip_remaining > 0
      assert state.buffer == <<>>

      state = WebSocketFrameRecorder.feed(state, second_chunk <> normal)

      refute state.dead
      assert state.skip_remaining == 0
      assert state.buffer == <<>>
    end

    test "fragmented message exceeding the aggregate cap is skipped, recording continues (L1.2)" do
      # Each fragment is small (passes the per-frame check); the reassembly
      # total crosses the cap → THIS message is dropped, the recorder lives.
      first = text_frame(String.duplicate("a", 40), 0, 0x1)
      cont = text_frame(String.duplicate("b", 40), 0, 0x0)
      fin_cont = text_frame(String.duplicate("c", 10), 1, 0x0)
      next_msg = text_frame("next", 1, 0x1)

      state =
        new_recorder(max_message_bytes: 64)
        |> WebSocketFrameRecorder.feed(first)
        # Crosses the cap → skipped.
        |> WebSocketFrameRecorder.feed(cont)
        # Tail of the skipped message → ignored (no fragment in progress).
        |> WebSocketFrameRecorder.feed(fin_cont)
        # A fresh message afterwards parses fine.
        |> WebSocketFrameRecorder.feed(next_msg)

      refute state.dead
      assert state.fragment == nil
      assert state.buffer == <<>>
    end

    test "fragmented message under the cap reassembles and recorder stays alive" do
      first = text_frame("hel", 0, 0x1)
      cont = text_frame("lo", 1, 0x0)

      state =
        new_recorder()
        |> WebSocketFrameRecorder.feed(first)
        |> WebSocketFrameRecorder.feed(cont)

      refute state.dead
      assert state.fragment == nil
      assert state.buffer == <<>>
    end

    test "PMD fragments split mid-deflate-stream reassemble in order" do
      # The deflate stream only inflates if the fragments are concatenated in
      # the right order — pins the prepend+reverse rewrite against reversal
      # bugs (inflate failure would flip the recorder dead).
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      compressed = IO.iodata_to_binary(:zlib.deflate(z, "hello compressed world", :sync))
      :ok = :zlib.close(z)

      # RFC 7692: strip the trailing 00 00 FF FF before framing.
      body = binary_part(compressed, 0, byte_size(compressed) - 4)
      half = div(byte_size(body), 2)
      part1 = binary_part(body, 0, half)
      part2 = binary_part(body, half, byte_size(body) - half)

      state =
        new_recorder(pmd: true)
        |> WebSocketFrameRecorder.feed(text_frame(part1, 0, 0x1, 1))
        |> WebSocketFrameRecorder.feed(text_frame(part2, 1, 0x0))

      refute state.dead
      assert state.fragment == nil
    end

    test "PMD deflate bomb inflating past the cap goes dead instead of materializing" do
      # ~64 KiB of zeros compresses to a few hundred bytes; with a 1 KiB cap
      # the bounded inflate must trip :too_large mid-stream.
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)

      compressed =
        IO.iodata_to_binary(:zlib.deflate(z, :binary.copy(<<0>>, 64 * 1024), :sync))

      :ok = :zlib.close(z)
      body = binary_part(compressed, 0, byte_size(compressed) - 4)

      state =
        new_recorder(pmd: true, max_message_bytes: 1024)
        |> WebSocketFrameRecorder.feed(text_frame(body, 1, 0x1, 1))

      assert state.dead
    end

    test "malformed stream flips dead and further input is ignored" do
      # server_to_client expects UNMASKED frames — a masked one is malformed,
      # and there is no way to resync a corrupt stream: recording stops for
      # the session (stamped via recording_stopped_reason).
      mask = <<1, 2, 3, 4>>
      masked_frame = <<1::1, 0::1, 0::2, 0x1::4, 1::1, 5::7>> <> mask <> <<0, 0, 0, 0, 0>>

      state = WebSocketFrameRecorder.feed(new_recorder(), masked_frame)
      assert state.dead

      state = WebSocketFrameRecorder.feed(state, text_frame("hi", 1, 0x1))
      assert state.dead
      assert state.buffer == <<>>
    end
  end

  describe "WebSocketRecorder.over_record_mailbox_cap?/1 (W5.2 mailbox degrade)" do
    alias ReactiveProxy.Proxy.WebSocketRecorder

    test "nil (recorder not running) is never over cap" do
      refute WebSocketRecorder.over_record_mailbox_cap?(nil)
    end

    test "a saturated mailbox trips the cap; an idle one does not" do
      # A suspended process accumulates whatever we send it.
      pid = spawn(fn -> Process.sleep(:infinity) end)

      refute WebSocketRecorder.over_record_mailbox_cap?(pid)

      for _ <- 1..1_000, do: send(pid, :filler)
      assert WebSocketRecorder.over_record_mailbox_cap?(pid)

      Process.exit(pid, :kill)
    end

    test "a dead pid is never over cap" do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      refute WebSocketRecorder.over_record_mailbox_cap?(pid)
    end
  end
end
