defmodule Alternera.Proxy.WebSocketFrameRecorderTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.WebSocketFrameRecorder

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
      for len <- Enum.to_list(0..9) ++ [127, 128, 1000, 1001, 65_537] do
        data = :crypto.strong_rand_bytes(len)
        mask = :crypto.strong_rand_bytes(4)

        assert WebSocketFrameRecorder.unmask(data, mask) == reference_unmask(data, mask),
               "unmask mismatch at payload length #{len} with mask #{inspect(mask)}"
      end
    end
  end

  # ---- streaming-capture harness ----

  defp new_recorder(opts \\ []) do
    test_pid = self()

    defaults = [
      record_fun: fn _ref, direction, type, payload, meta ->
        send(test_pid, {:recorded, direction, type, payload, meta})
      end
    ]

    WebSocketFrameRecorder.new(
      "session-#{System.unique_integer([:positive])}",
      Keyword.get(opts, :direction, :server_to_client),
      Keyword.merge(defaults, Keyword.delete(opts, :direction))
    )
  end

  # Unmasked (server→client) frame.
  defp frame(payload, opts \\ []) do
    fin = Keyword.get(opts, :fin, 1)
    opcode = Keyword.get(opts, :opcode, 0x1)
    rsv1 = Keyword.get(opts, :rsv1, 0)
    len = byte_size(payload)

    len_bytes =
      cond do
        len < 126 -> <<len::7>>
        len < 65_536 -> <<126::7, len::16>>
        true -> <<127::7, len::64>>
      end

    <<fin::1, rsv1::1, 0::2, opcode::4, 0::1, len_bytes::bitstring, payload::binary>>
  end

  # Masked (client→server) frame.
  defp masked_frame(payload, mask, opts) do
    fin = Keyword.get(opts, :fin, 1)
    opcode = Keyword.get(opts, :opcode, 0x1)
    len = byte_size(payload)

    len_bytes =
      cond do
        len < 126 -> <<len::7>>
        len < 65_536 -> <<126::7, len::16>>
        true -> <<127::7, len::64>>
      end

    masked = WebSocketFrameRecorder.unmask(payload, mask)

    <<fin::1, 0::1, 0::2, opcode::4, 1::1, len_bytes::bitstring, mask::binary, masked::binary>>
  end

  defp feed_in_chunks(state, bytes, chunk_size) do
    bytes
    |> :binary.bin_to_list()
    |> Enum.chunk_every(chunk_size)
    |> Enum.map(&:binary.list_to_bin/1)
    |> Enum.reduce(state, &WebSocketFrameRecorder.feed(&2, &1))
  end

  describe "streaming capture" do
    test "small message is recorded whole, untruncated" do
      state = WebSocketFrameRecorder.feed(new_recorder(), frame("hello"))

      refute state.dead
      assert state.buffer == <<>>

      assert_receive {:recorded, :server_to_client, :text, "hello",
                      %{total_size: 5, truncated?: false}}
    end

    test "masked client frame unmasks correctly (RFC example)" do
      mask = <<0x37, 0xFA, 0x21, 0x3D>>
      wire = <<0x81, 0x85>> <> mask <> <<0x7F, 0x9F, 0x4D, 0x51, 0x58>>

      state =
        new_recorder(direction: :client_to_server)
        |> WebSocketFrameRecorder.feed(wire)

      refute state.dead
      assert_receive {:recorded, :client_to_server, :text, "Hello", _meta}
    end

    test "masked payload split at every chunk size unmasks byte-identically" do
      mask = :crypto.strong_rand_bytes(4)
      payload = :crypto.strong_rand_bytes(257)

      for chunk_size <- [1, 2, 3, 4, 5, 7, 64, 300] do
        state =
          feed_in_chunks(
            new_recorder(direction: :client_to_server),
            masked_frame(payload, mask, opcode: 0x2),
            chunk_size
          )

        refute state.dead

        assert_receive {:recorded, :client_to_server, :binary, ^payload, _meta},
                       100,
                       "mismatch at chunk_size #{chunk_size}"
      end
    end

    test "message over the capture threshold records the prefix + true size + truncated flag" do
      payload = :binary.copy("x", 200)

      state =
        new_recorder(capture_threshold: 64)
        |> WebSocketFrameRecorder.feed(frame(payload))

      refute state.dead
      assert state.buffer == <<>>

      assert_receive {:recorded, _dir, :text, captured, %{total_size: 200, truncated?: true}}
      assert captured == :binary.copy("x", 64)
    end

    test "a huge message never accumulates beyond the capture threshold" do
      # 1 MiB message, 4 KiB capture threshold, fed in 8 KiB chunks: memory
      # in the recorder must stay ~threshold-sized throughout, and the
      # message must still be RECORDED (never skipped).
      payload = :crypto.strong_rand_bytes(1024 * 1024)

      state =
        new_recorder(capture_threshold: 4096)
        |> feed_in_chunks(frame(payload, opcode: 0x2), 8192)

      refute state.dead
      assert state.buffer == <<>>
      assert state.message == nil

      expected_prefix = binary_part(payload, 0, 4096)

      assert_receive {:recorded, _dir, :binary, ^expected_prefix,
                      %{total_size: 1_048_576, truncated?: true}}
    end

    test "redaction patterns that cannot be read stop neither the relay nor the recording" do
      # Not the map of directives the context holds, so reading it raises.
      ctx = %{
        session_id: "s",
        db_id: Uniq.UUID.uuid7(),
        tenant_id: Uniq.UUID.uuid7(),
        upstream_url: "ws://upstream.test",
        redaction: :broken
      }

      state =
        new_recorder(session_ctx: ctx, capture_threshold: 4)
        |> WebSocketFrameRecorder.feed(frame("0123456789"))

      refute state.dead

      # More than is kept, and told so: the recorder still redacts it.
      assert_receive {:recorded, _dir, :text, "01234567",
                      %{total_size: 10, truncated?: true, keep: 4}}
    end

    test "fragmented message reassembles across fragments" do
      state =
        new_recorder()
        |> WebSocketFrameRecorder.feed(frame("hel", fin: 0))
        |> WebSocketFrameRecorder.feed(frame("lo", fin: 1, opcode: 0x0))

      refute state.dead
      assert_receive {:recorded, _dir, :text, "hello", %{total_size: 5, truncated?: false}}
    end

    test "fragment total over the threshold records truncated instead of dying" do
      state =
        new_recorder(capture_threshold: 4)
        |> WebSocketFrameRecorder.feed(frame("aaa", fin: 0))
        |> WebSocketFrameRecorder.feed(frame("bbb", fin: 0, opcode: 0x0))
        |> WebSocketFrameRecorder.feed(frame("ccc", fin: 1, opcode: 0x0))

      refute state.dead
      assert_receive {:recorded, _dir, :text, "aaab", %{total_size: 9, truncated?: true}}

      # And the next message still records fine.
      state = WebSocketFrameRecorder.feed(state, frame("next"))
      refute state.dead
      assert_receive {:recorded, _dir, :text, "next", %{total_size: 4, truncated?: false}}
    end

    test "control frames interleaved with fragments are consumed, not recorded" do
      ping = frame("ping-payload", opcode: 0x9)

      state =
        new_recorder()
        |> WebSocketFrameRecorder.feed(frame("hel", fin: 0))
        |> WebSocketFrameRecorder.feed(ping)
        |> WebSocketFrameRecorder.feed(frame("lo", fin: 1, opcode: 0x0))

      refute state.dead
      assert_receive {:recorded, _dir, :text, "hello", _meta}
      refute_receive {:recorded, _, _, "ping-payload", _}, 10
    end

    # F90 of the 2026-12 security review: frames the recorder dropped while
    # staying alive let a peer relay unlimited data unrecorded, and
    # websocket_close_on_recording_stop never fired. They now stop
    # recording, which that option turns into the session's end.
    test "an orphan continuation frame stops recording" do
      state =
        new_recorder()
        |> WebSocketFrameRecorder.feed(frame("orphan", fin: 1, opcode: 0x0))

      assert WebSocketFrameRecorder.stopped?(state)
      refute_receive {:recorded, _, _, "orphan", _}, 10
    end

    test "a reserved opcode stops recording" do
      for opcode <- [0x3, 0x7, 0xB, 0xF] do
        state = WebSocketFrameRecorder.feed(new_recorder(), frame("data", opcode: opcode))
        assert WebSocketFrameRecorder.stopped?(state), "opcode #{opcode}"
      end
    end

    test "a control frame over 125 bytes or fragmented stops recording" do
      long_ping = frame(:binary.copy("p", 126), opcode: 0x9)

      assert WebSocketFrameRecorder.stopped?(
               WebSocketFrameRecorder.feed(new_recorder(), long_ping)
             )

      split_ping = frame("p", opcode: 0x9, fin: 0)

      assert WebSocketFrameRecorder.stopped?(
               WebSocketFrameRecorder.feed(new_recorder(), split_ping)
             )

      # A legal ping still passes.
      ok = WebSocketFrameRecorder.feed(new_recorder(), frame(:binary.copy("p", 125), opcode: 0x9))
      refute WebSocketFrameRecorder.stopped?(ok)
    end

    test "a 64-bit length with its top bit set stops recording" do
      header = <<1::1, 0::1, 0::2, 0x2::4, 0::1, 127::7, 1::1, 0::63>>
      state = WebSocketFrameRecorder.feed(new_recorder(), header <> "private stream")
      assert WebSocketFrameRecorder.stopped?(state)
    end

    test "a message that never gets its final frame is recorded at close, truncated" do
      state =
        new_recorder()
        |> WebSocketFrameRecorder.feed(frame("never ", fin: 0))
        |> WebSocketFrameRecorder.feed(frame("ends", fin: 0, opcode: 0x0))

      refute_receive {:recorded, _, _, _, _}, 10

      :ok = WebSocketFrameRecorder.close(state)
      assert_receive {:recorded, _dir, :text, "never ends", %{total_size: 10, truncated?: true}}
    end

    test "an open message replaced by a new one is recorded, truncated" do
      new_recorder()
      |> WebSocketFrameRecorder.feed(frame("stale", fin: 0))
      |> WebSocketFrameRecorder.feed(frame("fresh"))

      assert_receive {:recorded, _dir, :text, "stale", %{truncated?: true}}
      assert_receive {:recorded, _dir, :text, "fresh", %{truncated?: false}}
    end

    test "zero-length message is recorded" do
      state = WebSocketFrameRecorder.feed(new_recorder(), frame(""))

      refute state.dead
      assert_receive {:recorded, _dir, :text, "", %{total_size: 0, truncated?: false}}
    end

    test "malformed stream (mask-bit mismatch) flips dead and further input is ignored" do
      mask = <<1, 2, 3, 4>>
      bad = <<1::1, 0::1, 0::2, 0x1::4, 1::1, 5::7>> <> mask <> <<0, 0, 0, 0, 0>>

      state = WebSocketFrameRecorder.feed(new_recorder(), bad)
      assert state.dead

      state = WebSocketFrameRecorder.feed(state, frame("hi"))
      assert state.dead
      assert state.buffer == <<>>
      refute_receive {:recorded, _, _, _, _}, 10
    end
  end

  describe "permessage-deflate (streaming inflate)" do
    defp deflate(payload) do
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      compressed = IO.iodata_to_binary(:zlib.deflate(z, payload, :sync))
      :ok = :zlib.close(z)
      # RFC 7692: strip the trailing 00 00 FF FF before framing.
      binary_part(compressed, 0, byte_size(compressed) - 4)
    end

    test "compressed message inflates and records" do
      body = deflate("hello compressed world")

      state =
        new_recorder(pmd: true)
        |> WebSocketFrameRecorder.feed(frame(body, rsv1: 1))

      refute state.dead

      assert_receive {:recorded, _dir, :text, "hello compressed world",
                      %{total_size: 22, truncated?: false}}
    end

    test "PMD fragments split mid-deflate-stream reassemble in order" do
      body = deflate("hello compressed world")
      half = div(byte_size(body), 2)
      part1 = binary_part(body, 0, half)
      part2 = binary_part(body, half, byte_size(body) - half)

      state =
        new_recorder(pmd: true)
        |> WebSocketFrameRecorder.feed(frame(part1, fin: 0, rsv1: 1))
        |> WebSocketFrameRecorder.feed(frame(part2, fin: 1, opcode: 0x0))

      refute state.dead
      assert_receive {:recorded, _dir, :text, "hello compressed world", _meta}
    end

    test "a deflate bomb records truncated instead of dying (below the CPU ceiling)" do
      # 256 KiB of zeros compresses tiny; with a 1 KiB capture threshold the
      # message is recorded as a 1 KiB prefix with the honest inflated size.
      body = deflate(:binary.copy(<<0>>, 256 * 1024))

      state =
        new_recorder(pmd: true, capture_threshold: 1024)
        |> WebSocketFrameRecorder.feed(frame(body, rsv1: 1))

      refute state.dead

      assert_receive {:recorded, _dir, :text, captured, %{total_size: 262_144, truncated?: true}}

      assert byte_size(captured) == 1024
    end

    test "inflate output past the CPU ceiling stops recording for the session" do
      body = deflate(:binary.copy(<<0>>, 256 * 1024))

      state =
        new_recorder(pmd: true, capture_threshold: 1024, max_inflate_output: 64 * 1024)
        |> WebSocketFrameRecorder.feed(frame(body, rsv1: 1))

      assert state.dead
      refute_receive {:recorded, _, _, _, _}, 10
    end

    test "inflates when BUILT in one process and FED from another (the relay's shape)" do
      # zlib streams are owned by the process that called :zlib.open/0.
      # `WebSocketUpgrade` builds the recorders in the CONNECTION process
      # and `WebSocketRelay` then feeds them from a process per direction —
      # so a context opened at construction fails every inflate with
      # :not_on_controlling_process. Every other test here builds and feeds
      # in the same process, which is exactly why this went unseen.
      body = deflate("compressed across processes")
      recorder = new_recorder(pmd: true)
      parent = self()

      task =
        Task.async(fn ->
          send(parent, {:fed, WebSocketFrameRecorder.feed(recorder, frame(body, rsv1: 1))})
        end)

      Task.await(task)
      assert_receive {:fed, state}

      refute state.dead
      assert_receive {:recorded, _dir, :text, "compressed across processes", _meta}
    end

    test "a session's later messages still inflate from the feeding process" do
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      c1 = IO.iodata_to_binary(:zlib.deflate(z, "first across processes", :sync))
      c2 = IO.iodata_to_binary(:zlib.deflate(z, "first across processes too", :sync))
      :ok = :zlib.close(z)

      b1 = binary_part(c1, 0, byte_size(c1) - 4)
      b2 = binary_part(c2, 0, byte_size(c2) - 4)

      recorder = new_recorder(pmd: true)
      parent = self()

      Task.await(
        Task.async(fn ->
          state =
            recorder
            |> WebSocketFrameRecorder.feed(frame(b1, rsv1: 1))
            |> WebSocketFrameRecorder.feed(frame(b2, rsv1: 1))

          send(parent, {:fed, state})
        end)
      )

      assert_receive {:fed, state}
      refute state.dead
      assert_receive {:recorded, _dir, :text, "first across processes", _}
      assert_receive {:recorded, _dir, :text, "first across processes too", _}
    end

    test "consecutive compressed messages keep the shared context (takeover)" do
      # Compress two messages through ONE deflate context — the second
      # depends on the first's window; decoding both proves the inflate
      # context survives across messages.
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      c1 = IO.iodata_to_binary(:zlib.deflate(z, "first message body", :sync))
      c2 = IO.iodata_to_binary(:zlib.deflate(z, "first message body again", :sync))
      :ok = :zlib.close(z)

      b1 = binary_part(c1, 0, byte_size(c1) - 4)
      b2 = binary_part(c2, 0, byte_size(c2) - 4)

      state =
        new_recorder(pmd: true)
        |> WebSocketFrameRecorder.feed(frame(b1, rsv1: 1))
        |> WebSocketFrameRecorder.feed(frame(b2, rsv1: 1))

      refute state.dead
      assert_receive {:recorded, _dir, :text, "first message body", _}
      assert_receive {:recorded, _dir, :text, "first message body again", _}
    end
  end
end
