defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecControlFrameLimitTest do
  @moduledoc """
  The allowance `H2HolderCodec` gives a client for frames that make it write
  (PING, SETTINGS) or that carry no progress (empty DATA, PRIORITY, a
  WINDOW_UPDATE for a released stream, an empty CONTINUATION): a burst,
  refilled at a steady rate (`H2ControlFrameAllowance`). Past it the
  connection ends with GOAWAY(ENHANCE_YOUR_CALM).

  Same shape as `h2_holder_codec_reset_limit_test.exs`. `connect/2` sends
  one SETTINGS frame in the handshake, so each test's burst is one larger
  than the frames it then spends.
  """

  # async: false — `setup` stops every holder in the global `H2HolderRegistry`
  # and sets the :streaming_bridge_h2_to_h1 app env.

  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient

  alias AlterneraProxy.Proxy.Streaming.{H2HolderRegistry, H2HpackCodecPair}

  @enhance_your_calm 0xB
  @ping <<1, 2, 3, 4, 5, 6, 7, 8>>

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      if Process.alive?(pid) do
        try do
          GenServer.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Application.put_env(:alternera_proxy, :streaming_bridge_h2_to_h1, true)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :streaming_bridge_h2_to_h1) end)

    :ok
  end

  defmodule HelloPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "hello")
  end

  defp limited(burst, refill \\ 0) do
    [control_frame_burst: burst, control_frame_refill_per_second: refill]
  end

  defp assert_flood_close(conn) do
    assert {{:goaway, _last_sid, @enhance_your_calm, _debug}, _conn} = recv_content_frame(conn)
    assert_receive {:codec_done, _result}, 2_000
  end

  test "PINGs inside the burst are answered; the next one ends the connection" do
    conn = connect(Ecto.UUID.generate(), limited(4))

    conn =
      Enum.reduce(1..3, conn, fn _, conn ->
        :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, @ping))
        assert {{:ping, true, @ping}, conn} = recv_frame(conn)
        conn
      end)

    :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, @ping))
    assert_flood_close(conn)
  end

  test "SETTINGS and PRIORITY count" do
    conn = connect(Ecto.UUID.generate(), limited(3))

    :ok =
      :gen_tcp.send(conn.sock, [
        encode_frame(0x4, 0, 0, <<>>),
        encode_frame(0x2, 0, 1, <<0::1, 0::31, 15::8>>),
        encode_frame(0x2, 0, 3, <<0::1, 0::31, 15::8>>)
      ])

    assert_flood_close(conn)
  end

  test "empty CONTINUATION frames count, before the header block is dispatched" do
    conn = connect(Ecto.UUID.generate(), limited(4))
    {:ok, block, _} = H2HpackCodecPair.encode(conn.hpack, get_headers("127.0.0.1:1", "/"))

    # Four empty fragments, the last with END_HEADERS: one past the burst.
    :ok =
      :gen_tcp.send(conn.sock, [
        encode_frame(0x1, 0x1, 1, block),
        encode_frame(0x9, 0, 1, <<>>),
        encode_frame(0x9, 0, 1, <<>>),
        encode_frame(0x9, 0, 1, <<>>),
        encode_frame(0x9, 0x4, 1, <<>>)
      ])

    assert_flood_close(conn)
  end

  test "frames that make progress are not counted" do
    port = start_bandit(HelloPlug)
    authority = "127.0.0.1:#{port}"
    conn = connect(Ecto.UUID.generate(), [upstream_scheme: :http] ++ limited(1))

    for _ <- 1..5 do
      :ok =
        :gen_tcp.send(conn.sock, [
          encode_frame(0x6, 0x1, 0, @ping),
          encode_frame(0x4, 0x1, 0, <<>>),
          encode_frame(0x8, 0, 0, <<0::1, 100::31>>)
        ])
    end

    conn = send_request(conn, 1, get_headers(authority, "/"))
    assert {_conn, "200", "hello", _headers} = read_response(conn, 1)
  end

  test "the allowance refills with time" do
    conn = connect(Ecto.UUID.generate(), limited(2, 2))

    :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, @ping))
    assert {{:ping, true, @ping}, conn} = recv_frame(conn)
    Process.sleep(600)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, @ping))
    assert {{:ping, true, @ping}, conn} = recv_frame(conn)

    :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, @ping))
    assert_flood_close(conn)
  end
end
