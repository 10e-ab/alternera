defmodule AlterneraProxy.Proxy.ConnectionProtocolDetectorTest do
  use ExUnit.Case, async: true
  alias AlterneraProxy.Proxy.ConnectionProtocolDetector

  describe "identify_protocol/1" do
    test "detects HTTP/2 cleartext from preface" do
      http2_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
      assert ConnectionProtocolDetector.identify_protocol(http2_preface) == :http2_cleartext
    end

    test "preface plus extra bytes still classifies as :http2_cleartext" do
      http2_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

      assert ConnectionProtocolDetector.identify_protocol(http2_preface <> <<0::72>>) ==
               :http2_cleartext
    end

    test "detects HTTP/1.1 from GET request" do
      http1_request = "GET /path HTTP/1.1\r\nHost: example.com\r\n\r\n"
      assert ConnectionProtocolDetector.identify_protocol(http1_request) == :http1
    end

    test "detects HTTP/1.1 from POST request" do
      http1_request = "POST /api HTTP/1.1\r\nHost: example.com\r\n\r\n"
      assert ConnectionProtocolDetector.identify_protocol(http1_request) == :http1
    end

    test "detects HTTP/1.1 from CONNECT request" do
      connect_request = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n"
      assert ConnectionProtocolDetector.identify_protocol(connect_request) == :http1
    end

    test "detects TLS handshake" do
      # TLS 1.2 handshake start
      tls_handshake = <<0x16, 0x03, 0x03, 0x00, 0x01, "rest of handshake"::binary>>
      assert ConnectionProtocolDetector.identify_protocol(tls_handshake) == :tls
    end

    test "detects TLS 1.3 handshake" do
      # TLS 1.3 handshake start
      tls_handshake = <<0x16, 0x03, 0x04, 0x00, 0x01, "rest of handshake"::binary>>
      assert ConnectionProtocolDetector.identify_protocol(tls_handshake) == :tls
    end

    test "defaults to HTTP/1.1 for unknown data" do
      unknown_data = "UNKNOWN PROTOCOL\r\n"
      assert ConnectionProtocolDetector.identify_protocol(unknown_data) == :http1
    end
  end

  describe "validate_http2_preface/2" do
    test "validates complete HTTP/2 preface" do
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(socket)

      # Start a client that sends the preface
      spawn(fn ->
        {:ok, client} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
        http2_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
        :gen_tcp.send(client, http2_preface <> "extra data")
        :timer.sleep(100)
        :gen_tcp.close(client)
      end)

      # Accept connection and validate preface
      {:ok, client_socket} = :gen_tcp.accept(socket, 1000)

      # Read initial data (simulating what detect_protocol would do)
      {:ok, initial_data} = :gen_tcp.recv(client_socket, 0, 1000)

      # Validate the preface
      result = ConnectionProtocolDetector.validate_http2_preface(client_socket, initial_data)
      assert {:ok, "extra data"} = result

      :gen_tcp.close(client_socket)
      :gen_tcp.close(socket)
    end

    test "rejects invalid HTTP/2 preface" do
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(socket)

      # Start a client that sends invalid preface
      spawn(fn ->
        {:ok, client} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
        :gen_tcp.send(client, "GET / HTTP/1.1\r\n\r\n")
        :timer.sleep(100)
        :gen_tcp.close(client)
      end)

      # Accept connection
      {:ok, client_socket} = :gen_tcp.accept(socket, 1000)

      # Read initial data
      {:ok, initial_data} = :gen_tcp.recv(client_socket, 0, 1000)

      # Try to validate as HTTP/2 preface (should fail)
      result = ConnectionProtocolDetector.validate_http2_preface(client_socket, initial_data)
      assert {:error, :invalid_preface} = result

      :gen_tcp.close(client_socket)
      :gen_tcp.close(socket)
    end
  end
end
