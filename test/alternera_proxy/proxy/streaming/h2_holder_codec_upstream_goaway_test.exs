defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecUpstreamGoawayTest do
  @moduledoc """
  An upstream's `GOAWAY` stays on the upstream connection (H2-10 in
  `docs/PROXY_SECURITY_REVIEW.md`).

  A client connection can carry streams for several upstreams, and a relay's
  connection carries the streams of many clients, so one origin announcing
  its shutdown must not tell the client that the connection to the proxy is
  going away. The holder already settles each of its streams: a stream above
  the upstream's last id is reset with `REFUSED_STREAM`, the others finish,
  and the next stream for that upstream gets a fresh holder.

  The holder's event is handed to the codec directly: what is under test is
  what the codec does with it.
  """
  use ExUnit.Case, async: true

  import AlterneraProxy.H2TestClient

  @ping 0x6
  @enhance_your_calm 0xB

  setup do
    # Private ownership: this module is async, and a shared owner would take
    # over the connections of every test running beside it.
    AlterneraProxy.TestHelpers.checkout_proxy_repos!(shared: false)
    :ok
  end

  # Every frame the codec sends up to its answer to our PING: the PING is
  # read after the holder event, so what the event produced comes first.
  defp frames_until_ping_ack(conn, acc \\ []) do
    case recv_frame(conn) do
      {{:ping, true, _payload}, _conn} -> Enum.reverse(acc)
      {frame, conn} -> frames_until_ping_ack(conn, [frame | acc])
    end
  end

  test "the upstream's GOAWAY is not relayed to the client" do
    conn = connect(Ecto.UUID.generate())

    send(conn.codec, {:h2_holder, self(), {:goaway, 1, @enhance_your_calm}})
    :ok = :gen_tcp.send(conn.sock, encode_frame(@ping, 0, 0, <<1::64>>))

    frames = frames_until_ping_ack(conn)

    refute Enum.any?(frames, &(elem(&1, 0) == :goaway)),
           "the client was sent #{inspect(frames)}"

    # The connection is still open for new streams.
    :ok = :gen_tcp.send(conn.sock, encode_frame(@ping, 0, 0, <<2::64>>))
    assert frames_until_ping_ack(conn) == []
    refute_received {:codec_done, _}
  end
end
