defmodule Alternera.Proxy.Streaming.H2MultiStreamDownloadE2ETest do
  @moduledoc """
  Codec + holder, end to end: several streams of one client connection
  download at once from one upstream connection.

  One upstream read then carries DATA for more than one stream, which the
  holder hands the codec in one `{:h2_streams, _}` message and the codec
  answers with one write to the client. Each stream must still get its own
  bytes, whole and in order.
  """
  # async: false — stops every holder in H2HolderRegistry in setup.
  use ExUnit.Case, async: false

  alias Alternera.H2TestClient
  alias Alternera.Proxy.Streaming.{H2HolderRegistry, H2HpackCodecPair}

  @size 1_048_576
  @sids [1, 3, 5, 7]

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    # `/fill/<byte>`: a megabyte of that byte, in 8 KiB chunks, so the
    # streams' frames interleave on the upstream connection.
    def call(%{path_info: ["fill", byte]} = conn, _opts) do
      chunk = :binary.copy(<<String.to_integer(byte)>>, 8_192)
      conn = send_chunked(conn, 200)

      Enum.reduce(1..128, conn, fn _, conn ->
        {:ok, conn} = chunk(conn, chunk)
        conn
      end)
    end
  end

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()

    on_exit(fn ->
      H2HolderRegistry
      |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
      |> Enum.each(&Process.exit(&1, :kill))
    end)

    :ok
  end

  test "each of four concurrent downloads arrives whole" do
    port = H2TestClient.start_bandit(Upstream)
    authority = "127.0.0.1:#{port}"
    conn = H2TestClient.connect(Ecto.UUID.generate(), recv_timeout_ms: 15_000)

    :ok =
      :gen_tcp.send(
        conn.sock,
        H2TestClient.encode_frame(0x8, 0, 0, <<0::1, length(@sids) * @size::31>>)
      )

    conn =
      Enum.reduce(@sids, conn, fn sid, conn ->
        conn =
          H2TestClient.send_request(
            conn,
            sid,
            H2TestClient.get_headers(authority, "/fill/#{sid}")
          )

        :ok =
          :gen_tcp.send(conn.sock, H2TestClient.encode_frame(0x8, 0, sid, <<0::1, @size::31>>))

        conn
      end)

    bodies = collect(conn, Map.new(@sids, &{&1, []}), MapSet.new(@sids))

    for sid <- @sids do
      body = bodies |> Map.fetch!(sid) |> Enum.reverse() |> IO.iodata_to_binary()
      assert byte_size(body) == @size
      assert body == :binary.copy(<<sid>>, @size), "stream #{sid} got another stream's bytes"
    end
  end

  defp collect(conn, bodies, open) do
    if MapSet.size(open) == 0 do
      bodies
    else
      case H2TestClient.recv_content_frame(conn) do
        {{:headers, sid, end_stream?, true, block}, conn} ->
          {:ok, _decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)

          open = if end_stream?, do: MapSet.delete(open, sid), else: open
          collect(%{conn | hpack: hpack}, bodies, open)

        {{:data, sid, end_stream?, payload, _}, conn} ->
          open = if end_stream?, do: MapSet.delete(open, sid), else: open
          collect(conn, Map.update!(bodies, sid, &[payload | &1]), open)

        {{:rst_stream, sid, code}, _conn} ->
          flunk("stream #{sid} was reset with #{code}")

        {_other, conn} ->
          collect(conn, bodies, open)
      end
    end
  end
end
