defmodule Alternera.Proxy.Streaming.H2HolderCodecContentLengthTest do
  @moduledoc """
  RFC 9113 §8.1.1 on the HTTP/2 → HTTP/2 path: a message whose DATA does not
  add up to its `content-length` is malformed, and the codec must not forward
  it, in either direction.

  * A response that breaks the count: the frame that breaks it is withheld,
    the client stream is reset with PROTOCOL_ERROR, an upstream still sending
    is reset too, and the row records `upstream_aborted /
    upstream_protocol_error`.
  * A request that breaks it: the frame is withheld, the client stream is
    reset with PROTOCOL_ERROR, the upstream half is cancelled, and the row
    records `proxy_refused / request_framing` in the `request_body` phase. A
    head that ends the stream while declaring a body is refused before
    anything reaches the upstream.

  Harness: `H2TestClient` driving frames by hand against a frame-scripted h2c
  upstream — Bandit will not send, or accept, a message that contradicts its
  own `content-length`.
  """
  # async: false — setup stops every holder in the global `H2HolderRegistry`,
  # which would tear down the upstream connections of any module running
  # alongside this one.
  use ExUnit.Case, async: false

  import Bitwise
  import Alternera.H2TestClient

  alias Alternera.Proxy.Streaming.H2FrameRouter
  alias Alternera.Proxy.Streaming.H2HolderRegistry
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.TrafficRepo

  # RFC 9113 §7
  @protocol_error 0x1

  @ok_response [
    {:headers, [{":status", "200"}, {"content-length", "2"}], false},
    {:data, "ok", true}
  ]

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()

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

    %{tenant: Alternera.TestHelpers.create_tenant(%{})}
  end

  describe "a response that contradicts its content-length is reset" do
    test "DATA ends short of it", %{tenant: tenant} do
      {events, row} =
        get(tenant, "GET", [
          {:headers, [{":status", "200"}, {"content-length", "10"}], false},
          {:data, "abcdef", true}
        ])

      # The head went out; the short final frame and its END_STREAM did not.
      assert [{:headers, _}, {:rst, @protocol_error}] = events
      assert_upstream_protocol_error(row)
      assert row.status_code == 200
      assert row.termination_phase == "response_body"
      assert row.response_advertised_bytes == 10
    end

    test "DATA runs past it: the extra bytes are withheld and the upstream is reset too", %{
      tenant: tenant
    } do
      {events, row} =
        get(tenant, "GET", [
          {:headers, [{":status", "200"}, {"content-length", "4"}], false},
          {:data, "ab", false},
          {:data, "cdefgh", false}
        ])

      # The four bytes within the declared length reach the client, in one
      # DATA frame or two as the upstream's frames fell into reads, and no
      # byte past it.
      assert [{:headers, _} | rest] = events
      {data, [{:rst, @protocol_error}]} = Enum.split_while(rest, &match?({:data, _}, &1))
      assert Enum.map_join(data, &elem(&1, 1)) == "abcd"

      assert_receive {:upstream_rst, @protocol_error}, 5_000
      assert_upstream_protocol_error(row)
      assert row.status_code == 200
    end

    test "a head that ends the stream while declaring a body", %{tenant: tenant} do
      {events, row} =
        get(tenant, "GET", [
          {:headers, [{":status", "200"}, {"content-length", "5"}], true}
        ])

      # Nothing was forwarded, so no status reached the client either.
      assert [{:rst, @protocol_error}] = events
      assert_upstream_protocol_error(row)
      assert row.status_code == nil
    end

    test "trailers that end the stream before the count is complete", %{tenant: tenant} do
      {events, row} =
        get(tenant, "GET", [
          {:headers, [{":status", "200"}, {"content-length", "10"}], false},
          {:data, "abc", false},
          {:headers, [{"x-checksum", "0"}], true}
        ])

      assert [{:headers, _}, {:data, "abc"}, {:rst, @protocol_error}] = events
      assert_upstream_protocol_error(row)
    end
  end

  describe "responses the count must leave alone" do
    test "the exact length over several frames, then trailers", %{tenant: tenant} do
      {events, row} =
        get(tenant, "GET", [
          {:headers, [{":status", "200"}, {"content-length", "6"}], false},
          {:data, "abc", false},
          {:data, "def", false},
          {:headers, [{"x-checksum", "0"}], true}
        ])

      # One DATA frame or two, as the upstream's frames fell into reads.
      assert [{:headers, _} | rest] = events
      {data, [{:headers, :end_stream}]} = Enum.split_while(rest, &match?({:data, _}, &1))
      assert Enum.map_join(data, &elem(&1, 1)) == "abcdef"
      assert_delivered(row)
    end

    test "a HEAD response declares a length it does not carry", %{tenant: tenant} do
      {events, row} =
        get(tenant, "HEAD", [
          {:headers, [{":status", "200"}, {"content-length", "10"}], true}
        ])

      assert [{:headers, :end_stream}] = events
      assert_delivered(row)
    end

    test "a 304 declares a length it does not carry", %{tenant: tenant} do
      {events, row} =
        get(tenant, "GET", [
          {:headers, [{":status", "304"}, {"content-length", "10"}], true}
        ])

      assert [{:headers, :end_stream}] = events
      assert_delivered(row)
    end

    test "no content-length at all", %{tenant: tenant} do
      {events, row} =
        get(tenant, "GET", [
          {:headers, [{":status", "200"}], false},
          {:data, "anything", true}
        ])

      assert [{:headers, _}, {:data, {"anything", :end_stream}}] = events
      assert_delivered(row)
    end
  end

  describe "a request that contradicts its content-length is reset" do
    # The stream's pipeline decision runs in a task
    # (`H2HolderCodec.start_decision/5`): when the frames land while it is
    # pending, nothing is forwarded before the contradiction is seen; when
    # the decision landed first, the frames within the length went upstream
    # and the stream is cancelled there. Either way the bytes past the length
    # never reach the upstream.
    test "DATA runs past it: the extra bytes never reach the upstream", %{tenant: tenant} do
      {events, row} =
        post(tenant, "4", [{:data, "ab", false}, {:data, "cdefgh", false}])

      assert [{:rst, @protocol_error}] = events
      refute_received {:upstream_data, "cdefgh", _}
      assert_request_framing(row)
    end

    test "DATA ends short of it: the short final frame never reaches the upstream", %{
      tenant: tenant
    } do
      {events, row} = post(tenant, "10", [{:data, "abc", true}])

      assert [{:rst, @protocol_error}] = events
      refute_received {:upstream_data, _, _}
      assert_request_framing(row)
    end

    test "trailers that end the stream before the count is complete", %{tenant: tenant} do
      {events, row} =
        post(tenant, "10", [{:data, "abc", false}, {:headers, [{"x-checksum", "0"}], true}])

      # The DATA within the length may have gone upstream (see above); the
      # trailers that end the stream short never do.
      assert [{:rst, @protocol_error}] = events
      assert_request_framing(row)
    end

    test "a head that ends the stream while declaring a body is refused before dispatch", %{
      tenant: tenant
    } do
      {conn, _port} = open(tenant, @ok_response)

      conn =
        send_frames(conn, 1, [
          {:headers, request_headers("127.0.0.1:1", "POST", "5"), true}
        ])

      assert [{:rst, @protocol_error}] = client_events(conn, 1, [])
      refute_received :upstream_got_request
    end
  end

  describe "requests the count must leave alone" do
    test "the exact length over several frames", %{tenant: tenant} do
      {events, row} = post(tenant, "6", [{:data, "abc", false}, {:data, "def", true}])

      assert [{:headers, _}, {:data, {"ok", :end_stream}}] = events
      # One DATA frame or two, as the client's frames fell into reads.
      assert_receive {:upstream_data, first, end_stream?}, 5_000

      if end_stream? do
        assert first == "abcdef"
      else
        assert first == "abc"
        assert_receive {:upstream_data, "def", true}, 5_000
      end

      assert_delivered(row)
    end

    test "the exact length, then trailers", %{tenant: tenant} do
      {events, row} =
        post(tenant, "3", [{:data, "abc", false}, {:headers, [{"x-checksum", "0"}], true}])

      assert [{:headers, _}, {:data, {"ok", :end_stream}}] = events
      assert_delivered(row)
    end
  end

  defp assert_upstream_protocol_error(row) do
    assert row.termination == "upstream_aborted"
    assert row.termination_reason == "upstream_protocol_error"
  end

  defp assert_request_framing(row) do
    assert row.termination == "proxy_refused"
    assert row.termination_reason == "request_framing"
    assert row.termination_phase == "request_body"
  end

  defp assert_delivered(row) do
    assert is_nil(row.termination)
    assert row.termination_reason == nil
  end

  # A bodiless request answered with `script` as soon as its head arrives.
  defp get(tenant, method, script) do
    {conn, port} = open(tenant, script)
    authority = "127.0.0.1:#{port}"
    conn = send_frames(conn, 1, [{:headers, request_headers(authority, method, nil), true}])
    assert_receive :upstream_got_request, 5_000

    {client_events(conn, 1, []), fetch_row(tenant.id)}
  end

  # A request declaring `content_length` whose body goes out as `frames`,
  # answered with a 200 once the upstream sees its END_STREAM.
  defp post(tenant, content_length, frames) do
    {conn, port} = open(tenant, @ok_response, respond_after: :request_end)
    authority = "127.0.0.1:#{port}"

    conn =
      send_frames(conn, 1, [
        {:headers, request_headers(authority, "POST", content_length), false} | frames
      ])

    {client_events(conn, 1, []), fetch_row(tenant.id)}
  end

  defp open(tenant, script, opts \\ []) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    respond_after = Keyword.get(opts, :respond_after, :request_head)
    upstream = spawn_link(fn -> scripted_upstream(listener, parent, script, respond_after) end)
    on_exit(fn -> Process.exit(upstream, :kill) end)

    # `H2TestClient.connect/2` disables recording by default.
    {connect(tenant.id, auth_info: %{}), port}
  end

  defp request_headers(authority, method, content_length) do
    headers = [
      {":method", method},
      {":scheme", "http"},
      {":authority", authority},
      {":path", "/length"}
    ]

    if content_length, do: headers ++ [{"content-length", content_length}], else: headers
  end

  # Client frames on `sid`: `{:headers, fields, end_stream?}` and
  # `{:data, bytes, end_stream?}`, in order.
  defp send_frames(conn, sid, frames) do
    Enum.reduce(frames, conn, fn
      {:headers, fields, end_stream?}, conn ->
        {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, fields)
        flags = 0x4 ||| if(end_stream?, do: 0x1, else: 0)
        :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, flags, sid, block))
        %{conn | hpack: hpack}

      {:data, bytes, end_stream?}, conn ->
        :ok =
          :gen_tcp.send(
            conn.sock,
            encode_frame(0x0, if(end_stream?, do: 0x1, else: 0), sid, bytes)
          )

        conn
    end)
  end

  # What the client saw on `sid`, until END_STREAM or a reset.
  defp client_events(conn, sid, acc) do
    case recv_content_frame(conn) do
      {{:headers, ^sid, true, true, _block}, _conn} ->
        Enum.reverse([{:headers, :end_stream} | acc])

      {{:headers, ^sid, false, true, block}, conn} ->
        client_events(conn, sid, [{:headers, block} | acc])

      {{:data, ^sid, true, payload, _}, _conn} ->
        Enum.reverse([{:data, {payload, :end_stream}} | acc])

      {{:data, ^sid, false, payload, _}, conn} ->
        client_events(conn, sid, [{:data, payload} | acc])

      {{:rst_stream, ^sid, code}, _conn} ->
        Enum.reverse([{:rst, code} | acc])

      {_other, conn} ->
        client_events(conn, sid, acc)
    end
  end

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_phase, termination_reason, " <>
             "response_advertised_bytes FROM http_exchanges WHERE tenant_id = $1 " <>
             "ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, termination, phase, reason, advertised]]}} ->
        %{
          status_code: status,
          termination: termination,
          termination_phase: phase,
          termination_reason: reason,
          response_advertised_bytes: advertised
        }

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  # ── scripted h2c upstream ────────────────────────────────────────────────
  #
  # Reports every request frame it receives — `:upstream_got_request` for the
  # head, `{:upstream_data, bytes, end_stream?}`, `{:upstream_rst, code}` —
  # and answers with `script` (`{:headers, fields, end_stream?}` and
  # `{:data, bytes, end_stream?}` frames, in order) once the request head
  # arrives, or once the request ends when `respond_after: :request_end`. It
  # keeps the socket open: a close would race a holder `{:closed, _}` into
  # the exchange.
  defp scripted_upstream(listener, parent, script, respond_after) do
    {:ok, sock} = :gen_tcp.accept(listener, 5_000)
    {:ok, _preface} = :gen_tcp.recv(sock, 24, 5_000)
    :ok = :gen_tcp.send(sock, encode_frame(0x4, 0x0, 0, <<>>))
    :ok = :gen_tcp.send(sock, encode_frame(0x4, 0x1, 0, <<>>))

    upstream_loop(%{
      sock: sock,
      parent: parent,
      script: script,
      respond_after: respond_after,
      router: H2FrameRouter.new(),
      sid: nil,
      responded?: false
    })
  end

  defp upstream_loop(up) do
    case :gen_tcp.recv(up.sock, 0) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(up.router, bytes)
        frames |> Enum.reduce(%{up | router: router}, &upstream_frame/2) |> upstream_loop()

      {:error, _closed} ->
        :ok
    end
  end

  defp upstream_frame({:headers, sid, end_stream?, true, _block}, %{sid: nil} = up) do
    send(up.parent, :upstream_got_request)
    up = %{up | sid: sid}

    if up.respond_after == :request_head or end_stream?, do: respond(up), else: up
  end

  defp upstream_frame({:headers, _sid, true, true, _block}, up), do: respond(up)

  defp upstream_frame({:data, _sid, end_stream?, bytes, _}, up) do
    send(up.parent, {:upstream_data, bytes, end_stream?})
    if end_stream?, do: respond(up), else: up
  end

  defp upstream_frame({:rst_stream, _sid, code}, up) do
    send(up.parent, {:upstream_rst, code})
    up
  end

  defp upstream_frame(_frame, up), do: up

  defp respond(%{responded?: true} = up), do: up

  defp respond(up) do
    _hpack =
      Enum.reduce(up.script, H2HpackCodecPair.new(4096, 4096), fn
        {:headers, fields, end_stream?}, hpack ->
          {:ok, block, hpack} = H2HpackCodecPair.encode(hpack, fields)
          flags = 0x4 ||| if(end_stream?, do: 0x1, else: 0)
          :ok = :gen_tcp.send(up.sock, encode_frame(0x1, flags, up.sid, block))
          hpack

        {:data, bytes, end_stream?}, hpack ->
          flags = if(end_stream?, do: 0x1, else: 0)
          :ok = :gen_tcp.send(up.sock, encode_frame(0x0, flags, up.sid, bytes))
          hpack
      end)

    %{up | responded?: true}
  end
end
