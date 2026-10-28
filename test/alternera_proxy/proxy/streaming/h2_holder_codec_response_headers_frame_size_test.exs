defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecResponseHeadersFrameSizeTest do
  @moduledoc """
  A response header block larger than the client's `SETTINGS_MAX_FRAME_SIZE`
  goes out as HEADERS plus CONTINUATION frames (H2-10 in
  `docs/PROXY_SECURITY_REVIEW.md`).

  Sent as one frame it is a frame the client must answer with a connection
  error (`FRAME_SIZE_ERROR`, RFC 9113 §4.2), which ends every other stream on
  that connection: an upstream could end a client's connection to the proxy
  by answering with large headers.

  The frames are read off the socket raw, because the frame router of
  `AlterneraProxy.H2TestClient` joins a continued block before a test sees it.
  """

  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo
  @moduletag :integration

  import Bitwise
  import AlterneraProxy.H2TestClient
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair

  @headers 0x1
  @continuation 0x9
  @end_stream 0x1
  @end_headers 0x4
  # What a client that sent no SETTINGS_MAX_FRAME_SIZE accepts.
  @max_frame_size 16_384

  # Random, so HPACK's Huffman coding does not shrink it below one frame.
  defp big_value, do: 30_000 |> :crypto.strong_rand_bytes() |> Base.encode64()

  defmodule BigHeaderPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      conn
      |> Plug.Conn.put_resp_header("x-big", Keyword.fetch!(opts, :value))
      |> Plug.Conn.send_resp(200, "ok")
    end
  end

  # The frames of stream `sid`, as `{type, flags, payload}`, up to and
  # including the one that ends the stream.
  defp raw_stream_frames(conn, sid) do
    assert conn.pending == []
    read_frames(conn.sock, sid, <<>>, [])
  end

  defp read_frames(sock, sid, buffer, acc) do
    case buffer do
      <<len::24, type::8, flags::8, _r::1, ^sid::31, payload::binary-size(len), rest::binary>> ->
        acc = [{type, flags, payload} | acc]

        if stream_done?(acc),
          do: Enum.reverse(acc),
          else: read_frames(sock, sid, rest, acc)

      <<len::24, _type::8, _flags::8, _sid::32, _payload::binary-size(len), rest::binary>> ->
        read_frames(sock, sid, rest, acc)

      _incomplete ->
        {:ok, bytes} = :gen_tcp.recv(sock, 0, 5_000)
        read_frames(sock, sid, buffer <> bytes, acc)
    end
  end

  # END_STREAM has been seen and no header block is left open: a HEADERS
  # frame carrying END_STREAM is still followed by its CONTINUATION frames.
  defp stream_done?(newest_first) do
    ended? =
      Enum.any?(newest_first, fn {type, flags, _} ->
        type in [0x0, @headers] and (flags &&& @end_stream) != 0
      end)

    block_closed? =
      case header_frames(newest_first) do
        [{_type, flags, _payload} | _] -> (flags &&& @end_headers) != 0
        [] -> true
      end

    ended? and block_closed?
  end

  defp header_frames(frames),
    do: Enum.filter(frames, fn {type, _, _} -> type in [@headers, @continuation] end)

  defp assert_continued_block(conn, frames, expected_value) do
    block_frames = header_frames(frames)
    {first, _, _} = hd(block_frames)

    assert first == @headers
    assert length(block_frames) > 1, "the header block went out as one frame"

    assert Enum.all?(block_frames, fn {_, _, payload} -> byte_size(payload) <= @max_frame_size end),
           "a frame is larger than the client's SETTINGS_MAX_FRAME_SIZE"

    assert block_frames |> tl() |> Enum.all?(fn {type, _, _} -> type == @continuation end)

    # END_HEADERS on the last frame of the block, and on that one only.
    assert Enum.map(block_frames, fn {_, flags, _} -> (flags &&& @end_headers) != 0 end) ==
             List.duplicate(false, length(block_frames) - 1) ++ [true]

    block = block_frames |> Enum.map(fn {_, _, payload} -> payload end) |> IO.iodata_to_binary()
    {:ok, decoded, _hpack} = H2HpackCodecPair.decode(conn.hpack, block)

    assert {":status", "200"} in decoded
    assert {"x-big", expected_value} in decoded
  end

  test "an upstream's large response head is continued, not sent as one frame" do
    value = big_value()
    port = start_bandit({BigHeaderPlug, value: value})
    tenant = create_tenant()

    conn = connect(tenant.id)
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/"))

    assert_continued_block(conn, raw_stream_frames(conn, 1), value)
  end
end
