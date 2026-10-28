defmodule AlterneraProxy.Conformance.H2cPreflightTest do
  @moduledoc """
  Every way the forward chain can be wrong, played back by a scripted
  socket: each shape here is a different prerequisite an operator has to
  fix, and `H2specRunner.classify_preflight/4` turns it into the sentence
  that names it.

  The `:no_settings_ack` case is finding F13's reproduction
  (`docs/H2SPEC_FORWARD_PLAN.md` §2.3) kept as a test: h2spec sends no
  HEADERS until the ACK arrives, so a door that never ACKs turns all 147
  cases into timeouts.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.H2cPreflight

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  @settings 0x4
  @headers 0x1
  @rst_stream 0x3
  @goaway 0x7
  @window_update 0x8

  # A server that runs `script.(socket)` on the first connection and then
  # closes. Returns the port it listened on.
  defp scripted(script) do
    test = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn_link(fn ->
        send(test, :listening)

        case :gen_tcp.accept(listen, 5_000) do
          {:ok, socket} ->
            script.(socket)
            :gen_tcp.close(socket)

          {:error, _} ->
            :ok
        end

        :gen_tcp.close(listen)
      end)

    assert_receive :listening, 1_000
    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  defp read_preface(socket) do
    # The preface plus one empty SETTINGS frame is 24 + 9 bytes.
    {:ok, _} = :gen_tcp.recv(socket, byte_size(@preface) + 9, 2_000)
    :ok
  end

  defp frame(type, flags, stream, payload \\ "") do
    H2cPreflight.frame(type, flags, stream, payload)
  end

  defp status_headers(status) do
    {block, _} = HPAX.encode(:no_store, [{":status", status}], HPAX.new(4_096))
    IO.iodata_to_binary(block)
  end

  defp run(port, extra \\ []) do
    H2cPreflight.run(
      Keyword.merge(
        [host: "127.0.0.1", port: port, authority: "http11probe:18081", timeout_ms: 500],
        extra
      )
    )
  end

  test "a healthy chain answers 200" do
    port =
      scripted(fn socket ->
        read_preface(socket)
        :gen_tcp.send(socket, [frame(@settings, 0, 0), frame(@settings, 0x1, 0)])
        # Wait for the HEADERS the client only sends once it has the ACK.
        {:ok, _} = :gen_tcp.recv(socket, 0, 2_000)
        :gen_tcp.send(socket, frame(@headers, 0x05, 1, status_headers("200")))
        Process.sleep(50)
      end)

    assert {:ok, %{status: 200, headers: headers}} = run(port)
    assert {":status", "200"} in headers
  end

  test "the ACK is waited for through the frames that legitimately precede it" do
    port =
      scripted(fn socket ->
        read_preface(socket)

        :gen_tcp.send(socket, [
          frame(@settings, 0, 0, <<3::16, 100::32>>),
          frame(@window_update, 0, 0, <<0::1, 65_535::31>>),
          frame(@settings, 0x1, 0)
        ])

        {:ok, _} = :gen_tcp.recv(socket, 0, 2_000)
        :gen_tcp.send(socket, frame(@headers, 0x05, 1, status_headers("502")))
        Process.sleep(50)
      end)

    assert {:ok, %{status: 502}} = run(port)
  end

  test "F13: server SETTINGS and a WINDOW_UPDATE, then silence, is :no_settings_ack" do
    # Byte-for-byte what scripts/h2_settings_ack_probe.exs measured against
    # the forward door before the fix.
    port =
      scripted(fn socket ->
        read_preface(socket)

        :gen_tcp.send(socket, [
          frame(@settings, 0, 0, <<3::16, 100::32, 4::16, 65_535::32>>),
          frame(@window_update, 0, 0, <<0::1, 983_041::31>>)
        ])

        Process.sleep(2_000)
      end)

    assert {:error, :no_settings_ack} = run(port)
  end

  test "a door that hangs up without a byte is told apart from one that never ACKs" do
    port = scripted(fn socket -> :gen_tcp.close(socket) end)
    assert {:error, :closed_before_ack} = run(port)
  end

  test "GOAWAY before the handshake finishes carries its error code" do
    port =
      scripted(fn socket ->
        read_preface(socket)
        :gen_tcp.send(socket, frame(@goaway, 0, 0, <<0::32, 0x0B::32>>))
        Process.sleep(50)
      end)

    assert {:error, {:goaway_before_ack, 0x0B}} = run(port)
  end

  test "GOAWAY after the handshake is a refusal of the REQUEST, not the connection" do
    port =
      scripted(fn socket ->
        read_preface(socket)
        :gen_tcp.send(socket, [frame(@settings, 0, 0), frame(@settings, 0x1, 0)])
        {:ok, _} = :gen_tcp.recv(socket, 0, 2_000)
        :gen_tcp.send(socket, frame(@goaway, 0, 0, <<1::32, 0x01::32>>))
        Process.sleep(50)
      end)

    assert {:error, {:goaway, 0x01}} = run(port)
  end

  test "a reset stream is reported as such" do
    port =
      scripted(fn socket ->
        read_preface(socket)
        :gen_tcp.send(socket, [frame(@settings, 0, 0), frame(@settings, 0x1, 0)])
        {:ok, _} = :gen_tcp.recv(socket, 0, 2_000)
        :gen_tcp.send(socket, frame(@rst_stream, 0, 1, <<0x02::32>>))
        Process.sleep(50)
      end)

    assert {:error, {:rst_stream, 0x02}} = run(port)
  end

  test "a handshake that completes but is never answered names that half" do
    port =
      scripted(fn socket ->
        read_preface(socket)
        :gen_tcp.send(socket, [frame(@settings, 0, 0), frame(@settings, 0x1, 0)])
        {:ok, _} = :gen_tcp.recv(socket, 0, 2_000)
        Process.sleep(2_000)
      end)

    assert {:error, {:closed_before_response, :timeout}} = run(port)
  end

  test "nothing listening is a connect failure, not a protocol one" do
    # Claim a port, then release it: the number is real and free.
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)

    assert {:error, {:connect, :econnrefused}} = run(port)
  end

  test "a frame split across two packets is still one frame" do
    port =
      scripted(fn socket ->
        read_preface(socket)
        ack = frame(@settings, 0x1, 0)
        <<first::binary-size(4), rest::binary>> = frame(@settings, 0, 0) <> ack
        :gen_tcp.send(socket, first)
        Process.sleep(20)
        :gen_tcp.send(socket, rest)
        {:ok, _} = :gen_tcp.recv(socket, 0, 2_000)
        :gen_tcp.send(socket, frame(@headers, 0x05, 1, status_headers("200")))
        Process.sleep(50)
      end)

    assert {:ok, %{status: 200}} = run(port)
  end

  test "the request carries the authority it was given" do
    test = self()

    port =
      scripted(fn socket ->
        read_preface(socket)
        :gen_tcp.send(socket, [frame(@settings, 0, 0), frame(@settings, 0x1, 0)])
        # The client's SETTINGS ACK and its HEADERS are two writes and may
        # arrive as two packets: take the ACK by length, then the rest.
        {:ok, ack} = :gen_tcp.recv(socket, 9, 2_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 2_000)
        send(test, {:request, ack <> request})
        :gen_tcp.send(socket, frame(@headers, 0x05, 1, status_headers("200")))
        Process.sleep(50)
      end)

    assert {:ok, %{status: 200}} = run(port, authority: "example:18081", path: "/health")
    assert_receive {:request, data}, 1_000

    # Our own ACK of the server's SETTINGS comes first — owed by RFC 9113
    # §6.5.3, and the preflight should not model a client that skips it.
    assert <<0::24, @settings, 0x1, 0::1, 0::31, rest::binary>> = data

    assert <<len::24, @headers, flags::8, _r::1, 1::31, block::binary-size(len)>> = rest
    # END_HEADERS and END_STREAM: a preflight with no body is one frame.
    assert flags == 0x05
    assert {:ok, headers, _} = HPAX.decode(block, HPAX.new(4_096))
    assert {":authority", "example:18081"} in headers
    assert {":path", "/health"} in headers
    assert {":method", "GET"} in headers
    assert {":scheme", "http"} in headers
  end
end
