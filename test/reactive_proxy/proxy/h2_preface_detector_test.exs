defmodule ReactiveProxy.Proxy.H2PrefaceDetectorTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.H2PrefaceDetector

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  describe "detect/1" do
    test "returns :preface_present for the exact 24-byte preface" do
      assert byte_size(@preface) == 24
      assert H2PrefaceDetector.detect(@preface) == :preface_present
    end

    test "returns :preface_present when more bytes follow the preface" do
      extra = @preface <> <<0, 0, 0, 4, 0, 0, 0, 0, 0>>
      assert H2PrefaceDetector.detect(extra) == :preface_present
    end

    test "returns :need_more_bytes for the empty binary" do
      assert H2PrefaceDetector.detect(<<>>) == :need_more_bytes
    end

    test "returns :need_more_bytes for every non-empty proper prefix of the preface" do
      for n <- 1..23 do
        prefix = binary_part(@preface, 0, n)

        assert H2PrefaceDetector.detect(prefix) == :need_more_bytes,
               "expected :need_more_bytes for prefix length #{n}"
      end
    end

    test "returns :preface_absent for HTTP/1.x method letter as first byte" do
      assert H2PrefaceDetector.detect("GET / HTTP/1.1\r\n\r\n") == :preface_absent
    end

    test "returns :preface_absent for any first byte incompatible with 'P'" do
      for byte <- [0x00, 0x01, 0x20, 0x40, ?A, ?O, ?Q, ?Z] do
        assert H2PrefaceDetector.detect(<<byte>>) == :preface_absent,
               "expected :preface_absent for first byte 0x#{Integer.to_string(byte, 16)}"
      end
    end

    test "returns :preface_absent when first 24 bytes mismatch in any position" do
      # Mutate position 5 ('*' becomes '+') — clearly not the preface
      mutated = "PRI *+HTTP/2.0\r\n\r\nSM\r\n\r\n"
      assert byte_size(mutated) == 24
      assert H2PrefaceDetector.detect(mutated) == :preface_absent
    end
  end
end
