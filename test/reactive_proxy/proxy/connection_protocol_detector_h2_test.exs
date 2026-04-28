defmodule ReactiveProxy.Proxy.ConnectionProtocolDetectorH2Test do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.ConnectionProtocolDetector

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  describe "H2PrefaceDetector wiring (existing behavior preserved)" do
    test "the full 24-byte preface classifies as :http2_cleartext (regression baseline)" do
      assert ConnectionProtocolDetector.identify_protocol(@preface) == :http2_cleartext
    end

    test "preface plus extra bytes still classifies as :http2_cleartext" do
      assert ConnectionProtocolDetector.identify_protocol(@preface <> <<0::72>>) ==
               :http2_cleartext
    end

    test "an HTTP/1.1 method letter classifies as :http1" do
      assert ConnectionProtocolDetector.identify_protocol("GET / HTTP/1.1\r\n\r\n") == :http1
    end
  end

  describe "partial input handling (new behavior — needs H2PrefaceDetector integration)" do
    test "a 1-byte 'P' MUST NOT be classified as :http1 prematurely" do
      # Today identify_protocol/1 falls through to :http1 for any input that
      # doesn't fully match. After T043 wires H2PrefaceDetector in, partial
      # preface bytes MUST be classified as :need_more_bytes (or whatever
      # symbol the detector returns) so the caller can read more before
      # deciding.
      result = ConnectionProtocolDetector.identify_protocol("P")
      refute result == :http1
    end

    test "a 16-byte prefix 'PRI * HTTP/2.0\\r\\n' MUST NOT be classified as :http1" do
      prefix = binary_part(@preface, 0, 16)
      result = ConnectionProtocolDetector.identify_protocol(prefix)
      refute result == :http1
    end
  end
end
