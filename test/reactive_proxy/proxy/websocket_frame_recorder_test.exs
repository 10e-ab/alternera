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
end
