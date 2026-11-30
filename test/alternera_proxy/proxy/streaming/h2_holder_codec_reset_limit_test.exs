defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecResetLimitTest do
  @moduledoc """
  The allowance `H2HolderCodec` gives a client for resetting streams it has
  open (finding H2-4 of `docs/PROXY_SECURITY_REVIEW.md`).

  A stream the client opens and resets costs a rule evaluation, a stream
  budget claim, an upstream request and a recorded row, and never counts
  against concurrency, so the number of them is limited per connection: a
  burst, refilled at a steady rate. Past it the connection ends with
  GOAWAY(ENHANCE_YOUR_CALM).

  Same shape as `h2_holder_codec_protocol_error_test.exs`: a real Bandit
  HTTP/1.1 upstream, the codec on the server end of a loopback pair, and
  `AlterneraProxy.H2TestClient` as the client. The tests pass a small
  allowance through the codec's options.
  """

  # async: false — `setup` stops every holder in the global `H2HolderRegistry`
  # and sets the :streaming_bridge_h2_to_h1 app env.

  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient

  alias AlterneraProxy.Proxy.Streaming.{H2HolderCodec, H2HolderRegistry, H2HpackCodecPair}

  @enhance_your_calm 0xB
  @cancel 0x8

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

  defp connect_to_upstream(opts) do
    port = start_bandit(HelloPlug)
    conn = connect(Ecto.UUID.generate(), [upstream_scheme: :http] ++ opts)
    {conn, "127.0.0.1:#{port}"}
  end

  # Opens `sid` with a request whose body never comes, then resets it: a
  # stream the codec is still tracking when the RST_STREAM arrives.
  defp open_and_reset(conn, authority, sid) do
    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, post_headers(authority, "/"))
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, 0x4, sid, block))
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, sid, <<@cancel::32>>))
    %{conn | hpack: hpack}
  end

  defp get(conn, authority, sid) do
    conn = send_request(conn, sid, get_headers(authority, "/"))
    {conn, status, body, _headers} = read_response(conn, sid)
    {conn, status, body}
  end

  test "the allowance is a burst of 1000, refilled at 33 a second" do
    assert H2HolderCodec.reset_allowance() == %{burst: 1_000, refill_per_second: 33}
  end

  test "resets inside the burst leave the connection serving; the next one ends it" do
    {conn, authority} = connect_to_upstream(reset_burst: 3, reset_refill_per_second: 0)

    conn =
      conn
      |> open_and_reset(authority, 1)
      |> open_and_reset(authority, 3)
      |> open_and_reset(authority, 5)

    assert {conn, "200", "hello"} = get(conn, authority, 7)

    conn = open_and_reset(conn, authority, 9)

    assert {{:goaway, _last_sid, @enhance_your_calm, _debug}, _conn} = recv_content_frame(conn)
    assert_receive {:codec_done, _result}, 2_000
  end

  test "the allowance refills with time" do
    {conn, authority} = connect_to_upstream(reset_burst: 1, reset_refill_per_second: 5)

    conn = open_and_reset(conn, authority, 1)
    Process.sleep(300)
    conn = open_and_reset(conn, authority, 3)

    assert {conn, "200", "hello"} = get(conn, authority, 5)

    conn = open_and_reset(conn, authority, 7)
    assert {{:goaway, _last_sid, @enhance_your_calm, _debug}, _conn} = recv_content_frame(conn)
  end

  test "a reset of a stream that has already finished is not counted" do
    {conn, authority} = connect_to_upstream(reset_burst: 1, reset_refill_per_second: 0)

    {conn, "200", "hello"} = get(conn, authority, 1)

    for _ <- 1..5 do
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<@cancel::32>>))
    end

    assert {_conn, "200", "hello"} = get(conn, authority, 3)
  end

  # CVE-2025-8671 ("MadeYouReset"): the client never sends RST_STREAM. It opens
  # a stream and then breaks the protocol on it, so the PROXY resets it, at the
  # same cost. Those resets are charged to the same allowance.
  describe "resets the codec sends for the client's own protocol errors" do
    defp open_and_provoke_reset(conn, authority, sid) do
      {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, post_headers(authority, "/"))
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, 0x4, sid, block))
      # WINDOW_UPDATE with a zero increment on an open stream: a stream error.
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x8, 0, sid, <<0::32>>))
      %{conn | hpack: hpack}
    end

    test "are counted, and past the allowance the connection ends" do
      {conn, authority} = connect_to_upstream(reset_burst: 2, reset_refill_per_second: 0)

      conn = open_and_provoke_reset(conn, authority, 1)
      assert {{:rst_stream, 1, _code}, conn} = recv_content_frame(conn)

      conn = open_and_provoke_reset(conn, authority, 3)
      assert {{:rst_stream, 3, _code}, conn} = recv_content_frame(conn)

      assert {conn, "200", "hello"} = get(conn, authority, 5)

      conn = open_and_provoke_reset(conn, authority, 7)
      assert {{:rst_stream, 7, _code}, conn} = recv_content_frame(conn)
      assert {{:goaway, _last_sid, @enhance_your_calm, _debug}, _conn} = recv_content_frame(conn)
      assert_receive {:codec_done, _result}, 2_000
    end
  end
end
