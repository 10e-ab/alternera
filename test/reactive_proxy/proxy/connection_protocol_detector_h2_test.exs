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

  describe "partial input handling (H2PrefaceDetector integration, T043)" do
    test "a 1-byte 'P' MUST NOT be classified as :http1 prematurely" do
      # Partial preface bytes classify as :need_more_bytes so the caller
      # (detect_protocol/2) reads more before deciding.
      assert ConnectionProtocolDetector.identify_protocol("P") == :need_more_bytes
    end

    test "a 16-byte prefix 'PRI * HTTP/2.0\\r\\n' MUST NOT be classified as :http1" do
      prefix = binary_part(@preface, 0, 16)
      assert ConnectionProtocolDetector.identify_protocol(prefix) == :need_more_bytes
    end

    test "detect_protocol/2 reads on until a preface split across TCP segments resolves" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)

      spawn(fn ->
        {:ok, client} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
        :ok = :gen_tcp.send(client, binary_part(@preface, 0, 16))
        :timer.sleep(50)
        :ok = :gen_tcp.send(client, binary_part(@preface, 16, byte_size(@preface) - 16))
        :timer.sleep(200)
        :gen_tcp.close(client)
      end)

      {:ok, sock} = :gen_tcp.accept(listener, 1_000)

      assert {:ok, :http2_cleartext, data} =
               ConnectionProtocolDetector.detect_protocol(sock, "test-split-preface")

      assert data == @preface

      :gen_tcp.close(sock)
      :gen_tcp.close(listener)
    end
  end
end
