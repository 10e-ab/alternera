defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecProtocolErrorTest do
  @moduledoc """
  Error-code conformance for `H2HolderCodec` on the H2→H1 bridge —
  findings F16, F17 and F18 of `docs/CONFORMANCE_FINDINGS.md`, measured by
  the reverse `h2spec` baseline on 2026-08-23.

  All three were invisible in the h2spec report itself, which is why they
  need tests here rather than a re-run:

    * **F16** — h2spec's `VerifyStreamError` keeps reading after a
      RST_STREAM carrying the wrong code, so eight `http2/8.1.2.3` /
      `http2/8.1.2.6` cases scored as "got Timeout" while the codec was in
      fact answering within a millisecond. RFC 9113 §8.1.1: a malformed
      request MUST be a stream error of type PROTOCOL_ERROR (0x1), not
      INTERNAL_ERROR (0x2) — which tells the client *we* broke and invites
      a retry that fails identically.

    * **F17** — `generic/5/1` sends an INDEXED static-table entry whose
      value is empty; HPAX decodes it as `nil` and the H1 head builder
      raised on the non-iodata term, refusing the stream.

    * **F18** — malformed Huffman raised inside HPAX and closed the whole
      connection with no GOAWAY at all. The three `hpack/5.2` cases
      *passed* on that behaviour, because a closed connection satisfies
      their "GOAWAY(COMPRESSION_ERROR) / Connection closed" check.

  Same shape as `bridging_h2_to_h1_e2e_test.exs`: a real Bandit HTTP/1.1
  upstream, the codec on the server end of a loopback pair, and
  `AlterneraProxy.H2TestClient` acting as the H2 client.
  """

  use ExUnit.Case, async: false

  import Bitwise, only: [|||: 2]
  import AlterneraProxy.H2TestClient

  alias AlterneraProxy.Proxy.StreamBudget
  alias AlterneraProxy.Proxy.Streaming.{H2HolderCodec, H2HolderRegistry, H2HpackCodecPair}

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  # RFC 9113 §7 error codes.
  @protocol_error 0x1
  @internal_error 0x2
  @compression_error 0x9
  @frame_size_error 0x6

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

    # Route through the H2→H1 translator (where the request validator lives)
    # rather than the direct H2→H2 holder path.
    Application.put_env(:alternera_proxy, :streaming_bridge_h2_to_h1, true)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :streaming_bridge_h2_to_h1) end)

    :ok
  end

  defmodule HelloPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "hello from h1 upstream")
    end
  end

  defp connect_to_upstream do
    port = start_bandit(HelloPlug)
    conn = connect(Ecto.UUID.generate(), upstream_scheme: :http)
    {conn, "127.0.0.1:#{port}"}
  end

  # Sends a HEADERS frame carrying `block` verbatim (END_STREAM + END_HEADERS),
  # bypassing `send_request/4`'s encoding so a test can put arbitrary bytes —
  # a duplicated pseudo-header, an indexed static entry, bad Huffman — on the
  # wire.
  defp send_raw_headers(conn, sid, block, flags \\ end_stream_and_end_headers()) do
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, flags, sid, block))
    conn
  end

  defp end_stream_and_end_headers, do: 0x1 ||| 0x4

  defp encode_block(conn, headers) do
    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, headers)
    {block, %{conn | hpack: hpack}}
  end

  describe "F16 — a malformed request is a stream error of type PROTOCOL_ERROR" do
    test "missing :method (h2spec http2/8.1.2.3/2)" do
      {conn, authority} = connect_to_upstream()

      {block, conn} =
        encode_block(conn, [
          {":scheme", "http"},
          {":authority", authority},
          {":path", "/no-method"}
        ])

      conn = send_raw_headers(conn, 1, block)

      assert {{:rst_stream, 1, code}, _conn} = recv_content_frame(conn)
      refute code == @internal_error
      assert code == @protocol_error
    end

    test "duplicated :path (h2spec http2/8.1.2.3/7)" do
      {conn, authority} = connect_to_upstream()

      {block, conn} =
        encode_block(conn, [
          {":method", "GET"},
          {":scheme", "http"},
          {":authority", authority},
          {":path", "/dup"},
          {":path", "/dup"}
        ])

      conn = send_raw_headers(conn, 1, block)

      assert {{:rst_stream, 1, @protocol_error}, _conn} = recv_content_frame(conn)
    end

    test "an empty :path (h2spec http2/8.1.2.3/1)" do
      {conn, authority} = connect_to_upstream()

      {block, conn} =
        encode_block(conn, [
          {":method", "GET"},
          {":scheme", "http"},
          {":authority", authority},
          {":path", ""}
        ])

      conn = send_raw_headers(conn, 1, block)

      assert {{:rst_stream, 1, @protocol_error}, _conn} = recv_content_frame(conn)
    end

    test "more DATA than content-length declared (h2spec http2/8.1.2.6/2)" do
      {conn, authority} = connect_to_upstream()

      {block, conn} =
        encode_block(conn, [
          {":method", "POST"},
          {":scheme", "http"},
          {":authority", authority},
          {":path", "/overflow"},
          {"content-length", "2"}
        ])

      # HEADERS without END_STREAM, then a DATA frame three bytes longer than
      # the declared length. We already forwarded `Content-Length: 2` to the
      # pooled H1 connection, so the overflow bytes would be read there as the
      # start of the next request — refused mid-stream, and the client's fault.
      conn = send_raw_headers(conn, 1, block, 0x4)
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, 1, "overlong"))

      assert {{:rst_stream, 1, @protocol_error}, _conn} = recv_content_frame(conn)
    end
  end

  describe "a PRIORITY error on a tracked stream releases it" do
    test "a malformed PRIORITY on an open stream RSTs it AND drops the entry" do
      # RST_STREAM alone left `state.streams[sid]` and its StreamBudget claim
      # in place: the upstream kept streaming into a stream the client had
      # discarded, and the claim leaked until the connection closed —
      # repeatable per stream on a long-lived connection.
      tenant_id = Ecto.UUID.generate()
      port = start_bandit(HelloPlug)
      conn = connect(tenant_id, upstream_scheme: :http)
      authority = "127.0.0.1:#{port}"

      {block, conn} =
        encode_block(conn, [
          {":method", "POST"},
          {":scheme", "http"},
          {":authority", authority},
          {":path", "/slow"},
          {"content-length", "8"}
        ])

      # No END_STREAM — the stream stays open (and claimed) while we send the
      # malformed PRIORITY on it.
      conn = send_raw_headers(conn, 1, block, 0x4)

      assert eventually(fn -> elem(StreamBudget.get_budget(tenant_id), 0) >= 1 end),
             "expected the open stream to hold a budget claim"

      # PRIORITY with a 4-octet payload: §6.3 FRAME_SIZE_ERROR, a STREAM error.
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x2, 0x0, 1, <<0::32>>))

      assert {{:rst_stream, 1, @frame_size_error}, _conn} = recv_content_frame(conn)

      assert eventually(fn -> elem(StreamBudget.get_budget(tenant_id), 0) == 0 end),
             "the reset stream's budget claim leaked"
    end
  end

  describe "F17 — an indexed static-table entry with an empty value" do
    test "is served, not refused (h2spec generic/5/1)" do
      {conn, authority} = connect_to_upstream()

      {block, conn} =
        encode_block(conn, [
          {":method", "GET"},
          {":scheme", "http"},
          {":authority", authority},
          {":path", "/indexed"}
        ])

      # 0xBA — static index 58, `user-agent` with an empty value. HPAX hands
      # it back as `{"user-agent", nil}`; the H1 head builder raised on it
      # ("not an iodata term") and the translator's rescue refused the stream
      # with INTERNAL_ERROR. The literal form of the same header was always
      # served.
      conn = send_raw_headers(conn, 1, block <> <<0xBA>>)

      {_conn, status, body, _decoded} = read_response(conn, 1)

      assert status == "200"
      assert body == "hello from h1 upstream"
    end
  end

  describe "F18 — malformed Huffman is GOAWAY(COMPRESSION_ERROR)" do
    test "the connection is closed with a GOAWAY, not torn down silently (h2spec hpack/5.2/1)" do
      {conn, _authority} = connect_to_upstream()

      # A literal header with an incrementally-indexed name (`a`) whose value
      # is Huffman-encoded with padding longer than 7 bits. HPAX raises here.
      conn = send_raw_headers(conn, 1, <<0x40, 0x01, 0x61, 0x83, 0xFF, 0xFF, 0xFF>>)

      assert {{:goaway, _last_sid, @compression_error, _debug}, _conn} = recv_content_frame(conn)
    end
  end

  describe "the request header list is limited (RFC 9113 §6.5.2, §10.5.1)" do
    @enhance_your_calm 0xB

    test "the limit is advertised as SETTINGS_MAX_HEADER_LIST_SIZE" do
      [settings_frame | _] = H2HolderCodec.initial_server_settings_iodata(nil)

      <<_length::24, 0x4, 0, 0::32, payload::binary>> = IO.iodata_to_binary(settings_frame)
      settings = for <<id::16, value::32 <- payload>>, into: %{}, do: {id, value}

      assert settings[0x6] == H2HpackCodecPair.max_header_list_size()
    end

    test "a request whose header list is over it ends the connection with ENHANCE_YOUR_CALM" do
      {conn, authority} = connect_to_upstream()

      {block, conn} =
        encode_block(
          conn,
          get_headers(authority, "/") ++
            List.duplicate({"x-repeated", String.duplicate("v", 3_000)}, 30)
        )

      conn = send_raw_headers(conn, 1, block)

      assert {{:goaway, _last_sid, @enhance_your_calm, _debug}, _conn} = recv_content_frame(conn)
    end

    test "a request just under it is served" do
      {conn, authority} = connect_to_upstream()

      {block, conn} =
        encode_block(
          conn,
          get_headers(authority, "/") ++
            List.duplicate({"x-repeated", String.duplicate("v", 3_000)}, 15)
        )

      conn = send_raw_headers(conn, 1, block)

      assert {_conn, "200", "hello from h1 upstream", _decoded} = read_response(conn, 1)
    end
  end
end
