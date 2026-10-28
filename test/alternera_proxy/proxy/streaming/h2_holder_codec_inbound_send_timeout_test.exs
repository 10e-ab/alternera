defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecInboundSendTimeoutTest do
  @moduledoc """
  A client that stops reading its socket must not pin the codec.

  The listeners set no `send_timeout`, so a write to such a client blocked for
  ever; and because the codec traps exits, the ConnectionTracker's stale sweep
  (`Process.exit(pid, :timeout)`) only queued a message the blocked process
  never read. The codec now bounds its own sends and closes on expiry.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.H2TestClient
  alias AlterneraProxy.Proxy.Streaming.H2HolderCodec

  test "the inbound socket gets a send timeout that closes it" do
    {test_sock, codec_sock} = H2TestClient.loopback_pair()
    on_exit(fn -> :gen_tcp.close(test_sock) end)

    codec =
      spawn(fn ->
        receive do
          :start ->
            H2HolderCodec.handle_connection(codec_sock,
              tenant_id: nil,
              client_ip: "127.0.0.1",
              upstream_scheme: :http
            )
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec)
    send(codec, :start)

    # The server SETTINGS arriving means `handle_connection/2` is past its set-up.
    assert {:ok, _settings} = :gen_tcp.recv(test_sock, 0, 2_000)

    assert {:ok, [send_timeout: 30_000, send_timeout_close: true]} =
             :inet.getopts(codec_sock, [:send_timeout, :send_timeout_close])
  end

  test "a client that reads nothing gets its connection closed, not a codec blocked for ever" do
    conn = H2TestClient.connect(nil, inbound_send_timeout_ms: 300)

    # Every PING costs the codec a 17-byte ACK. The client never reads them,
    # so the socket buffers fill and the codec's write blocks.
    pings = :binary.copy(H2TestClient.encode_frame(0x6, 0, 0, <<0::64>>), 2_000)

    # The flood's sends block rather than time out. Once the codec is blocked
    # it stops reading, and the flooder simply stays blocked, holding the
    # socket open: closing it would end the codec through `:tcp_closed` and
    # prove nothing. A send timeout here used to stop the flood whenever the
    # codec was merely SLOW to read (a loaded machine) — the codec then drained
    # what was buffered, never filled the ACK path, never blocked, and the test
    # waited out the codec's 10 s idle timeout instead.
    flood = fn flood ->
      case :gen_tcp.send(conn.sock, pings) do
        :ok -> flood.(flood)
        {:error, _closed} -> Process.sleep(:infinity)
      end
    end

    spawn_link(fn ->
      receive do
        :go -> flood.(flood)
      end
    end)
    |> tap(&:gen_tcp.controlling_process(conn.sock, &1))
    |> send(:go)

    assert_receive {:codec_done, {:ok, _summary}}, 10_000
  end
end
