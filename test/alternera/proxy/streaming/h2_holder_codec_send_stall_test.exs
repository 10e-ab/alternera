defmodule Alternera.Proxy.Streaming.H2HolderCodecSendStallTest do
  @moduledoc """
  Response bytes the codec holds because the client's flow-control window is
  closed (findings H2-1 and H2-2 of `docs/PROXY_SECURITY_REVIEW.md`).

  A client that never opens its window used to keep those bytes, and the
  upstream side of every such stream, for as long as it kept the connection
  alive. Two bounds now apply:

    * a stream whose queue has sent nothing for the inbound send timeout is
      reset, and its upstream side aborted;
    * the queues of one connection together hold no more than the
      per-connection cap; the stream that would cross it is reset.
  """

  use ExUnit.Case, async: true

  import Alternera.H2TestClient

  alias Alternera.Proxy.Streaming.{
    H2FrameRouter,
    H2HolderCodec,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  alias Alternera.Proxy.Streaming.Recording.Accumulator

  @cancel 0x8
  @rst_stream 0x3

  # How long a queue may send nothing before its stream is reset, in the
  # tests that drive a whole connection.
  @send_timeout_ms 150

  # Private ownership: the module is async. The codec runs in the test's tree
  # (`H2TestClient.connect/2`), and the holder and the bridge translator take
  # on its `$callers`, so the connections and the `ScopedEnv` override reach
  # them. Every tenant id is a fresh UUID, so no holder is shared with
  # another test; stop the ones this test's streams opened.
  defp connection_setup do
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)
    Alternera.ScopedEnv.put_test_override(:streaming_bridge_h2_to_h1, true)
    test_pid = self()
    on_exit(fn -> stop_own_holders(test_pid) end)
    :ok
  end

  defp stop_own_holders(test_pid) do
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.filter(&(test_pid in Alternera.ScopedEnv.callers_of(&1)))
    |> Enum.each(fn pid ->
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # Attaches `handler` to `event` for the events this test's processes emit
  # (the handler runs in the emitting process: the codec or the translator,
  # both in the test's tree).
  defp attach_own(event, fun) do
    test_pid = self()
    id = "#{inspect(event)}-#{inspect(test_pid)}"

    :telemetry.attach(
      id,
      event,
      fn _event, measurements, metadata, _ ->
        if test_pid in Alternera.ScopedEnv.caller_chain(),
          do: send(test_pid, fun.(measurements, metadata))
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defmodule BodyPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(%Plug.Conn{request_path: "/big"} = conn, _opts),
      do: Plug.Conn.send_resp(conn, 200, :binary.copy("b", 300_000))

    # A body sent a chunk at a time until the proxy stops taking it, at which
    # point the test is told that its upstream connection went away.
    def call(%Plug.Conn{request_path: "/endless"} = conn, _opts) do
      [encoded_pid] = Plug.Conn.get_req_header(conn, "x-test-pid")
      test_pid = encoded_pid |> Base.decode64!() |> :erlang.binary_to_term()

      conn = Plug.Conn.send_chunked(conn, 200)
      chunk = :binary.copy("c", 64 * 1024)

      Enum.reduce_while(1..1_000, conn, fn _, conn ->
        case Plug.Conn.chunk(conn, chunk) do
          {:ok, conn} ->
            {:cont, conn}

          {:error, _reason} ->
            send(test_pid, :upstream_connection_closed)
            {:halt, conn}
        end
      end)
    end

    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "hello")
  end

  describe "a connection whose client keeps its window closed" do
    setup do
      connection_setup()
    end

    test "the stalled stream is reset after the send timeout and the connection goes on" do
      port = start_bandit(BodyPlug)
      authority = "127.0.0.1:#{port}"

      conn =
        connect(Ecto.UUID.generate(),
          upstream_scheme: :http,
          inbound_send_timeout_ms: @send_timeout_ms
        )

      attach_own([:alternera, :streaming, :send_queue, :stalled], fn measurements, metadata ->
        {:stalled, measurements, metadata}
      end)

      # SETTINGS_INITIAL_WINDOW_SIZE = 0: the response body cannot be sent.
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x4, 0, 0, <<0x4::16, 0::32>>))

      conn = send_request(conn, 1, get_headers(authority, "/big"))

      # The response head comes (HEADERS are not flow-controlled), decoded
      # here so this client's HPACK table stays in step; the body cannot.
      assert {{:headers, 1, false, true, block}, conn} = recv_content_frame(conn)
      {:ok, [{":status", "200"} | _], hpack} = H2HpackCodecPair.decode(conn.hpack, block)
      conn = %{conn | hpack: hpack}

      assert {{:rst_stream, 1, @cancel}, conn} = recv_content_frame(conn)

      assert_receive {:stalled, %{bytes_queued: queued}, %{inbound_stream_id: 1}}
      assert queued > 0

      # The window opens again for new streams, and the connection serves them.
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x4, 0, 0, <<0x4::16, 65_535::32>>))
      conn = send_request(conn, 3, get_headers(authority, "/"))

      assert {_conn, "200", "hello", _headers} = read_response(conn, 3)
    end
  end

  describe "a client that opens its window a byte at a time" do
    setup do
      connection_setup()
    end

    # Any byte sent used to count as progress, so a WINDOW_UPDATE of 1 inside
    # each send timeout kept the stream, and the upstream connection behind
    # it, for as long as the client went on.
    test "is reset after the send timeout all the same" do
      port = start_bandit(BodyPlug)
      authority = "127.0.0.1:#{port}"

      conn =
        connect(Ecto.UUID.generate(),
          upstream_scheme: :http,
          inbound_send_timeout_ms: @send_timeout_ms
        )

      :ok = :gen_tcp.send(conn.sock, encode_frame(0x4, 0, 0, <<0x4::16, 0::32>>))
      conn = send_request(conn, 1, get_headers(authority, "/big"))

      assert {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)

      deadline = System.monotonic_time(:millisecond) + 3_000
      assert drip_until_reset(conn, deadline) == :reset
    end
  end

  # A one-byte WINDOW_UPDATE every 50 ms (a third of the send timeout),
  # reading what comes back, until the stream is reset or the deadline passes.
  defp drip_until_reset(conn, deadline) do
    if System.monotonic_time(:millisecond) > deadline do
      :still_open
    else
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x8, 0, 1, <<0::1, 1::31>>))
      Process.sleep(div(@send_timeout_ms, 3))
      drain_frames(conn, deadline)
    end
  end

  defp drain_frames(conn, deadline) do
    case :gen_tcp.recv(conn.sock, 0, 0) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(conn.router, bytes)
        conn = %{conn | router: router}

        if Enum.any?(frames, &match?({:rst_stream, 1, @cancel}, &1)),
          do: :reset,
          else: drain_frames(conn, deadline)

      {:error, :timeout} ->
        drip_until_reset(conn, deadline)
    end
  end

  describe "a stalled stream whose upstream is HTTP/1.1" do
    setup do
      connection_setup()
    end

    test "gives its upstream connection back when it is reset" do
      port = start_bandit(BodyPlug)
      authority = "127.0.0.1:#{port}"
      test_pid = self()

      conn =
        connect(Ecto.UUID.generate(),
          upstream_scheme: :http,
          inbound_send_timeout_ms: @send_timeout_ms
        )

      attach_own([:alternera, :streaming, :bridge, :flow_paused], fn _measurements, metadata ->
        {:bridge_paused, metadata}
      end)

      :ok = :gen_tcp.send(conn.sock, encode_frame(0x4, 0, 0, <<0x4::16, 0::32>>))

      conn =
        send_request(
          conn,
          1,
          get_headers(authority, "/endless") ++
            [{"x-test-pid", test_pid |> :erlang.term_to_binary() |> Base.encode64()}]
        )

      assert {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)

      # The queue passes its high-water mark and the translator stops reading
      # the upstream, holding its pooled connection.
      assert_receive {:bridge_paused, %{inbound_stream_id: 1}}, 2_000

      assert {{:rst_stream, 1, @cancel}, _conn} = recv_content_frame(conn)
      assert_receive :upstream_connection_closed, 5_000
    end
  end

  describe "the queue bounds, on a stream served from an upstream HTTP/2 connection" do
    setup do
      {test_sock, codec_sock} = loopback_pair()

      on_exit(fn ->
        :gen_tcp.close(test_sock)
        :gen_tcp.close(codec_sock)
      end)

      %{client: test_sock, codec_sock: codec_sock}
    end

    # A codec state with one open stream per sid, each served by a holder
    # that is this test process, and a client whose stream windows are zero.
    defp state_with_streams(codec_sock, sids, opts) do
      state =
        H2HolderCodec.test_init_state(
          codec_sock,
          [tenant_id: nil, idle_timeout_ms: 60_000] ++ opts
        )

      state =
        Enum.reduce(sids, state, fn sid, state ->
          ref = make_ref()
          handle = %{holder: self(), upstream_stream_id: sid, ref: ref}

          %{
            state
            | streams:
                Map.put(state.streams, sid, %{ref: ref, handle: handle, rec: %Accumulator{}}),
              stream_by_ref: Map.put(state.stream_by_ref, ref, sid)
          }
        end)

      H2HolderCodec.test_handle_inbound_frame(state, {:settings, false, [initial_window_size: 0]})
    end

    defp upstream_data(state, sid, bytes) do
      ref = state.streams[sid].ref
      H2HolderCodec.test_handle_holder_stream_event(state, ref, {:data, bytes, false})
    end

    # The frames the codec wrote to `codec_sock` so far. The codec state is
    # driven in this process and writes with `:gen_tcp.send/2`, so a frame
    # this process writes after it arrives after all of them: read up to it.
    @sentinel {0xFF, 0, "sentinel"}

    defp frames_written(client, codec_sock) do
      {type, sid, payload} = @sentinel
      :ok = :gen_tcp.send(codec_sock, encode_frame(type, 0, sid, payload))
      read_to_sentinel(client, <<>>)
    end

    defp read_to_sentinel(client, acc) do
      frames = parse_frames(acc)

      case Enum.split_while(frames, &(&1 != @sentinel)) do
        {written, [@sentinel]} ->
          written

        {_frames, []} ->
          {:ok, bytes} = :gen_tcp.recv(client, 0, 2_000)
          read_to_sentinel(client, acc <> bytes)
      end
    end

    defp parse_frames(<<len::24, type::8, _flags::8, _r::1, sid::31, rest::binary>>)
         when byte_size(rest) >= len do
      <<payload::binary-size(^len), tail::binary>> = rest
      [{type, sid, payload} | parse_frames(tail)]
    end

    defp parse_frames(_), do: []

    test "a queue that sends nothing for the send timeout resets the stream on both sides",
         %{client: client, codec_sock: codec_sock} do
      state = state_with_streams(codec_sock, [1], inbound_send_timeout_ms: 100)
      state = upstream_data(state, 1, :binary.copy("x", 40_000))

      assert state.pending_send_bytes[1] == 40_000

      assert_receive {:send_stall_check, 1}, 1_000
      state = H2HolderCodec.test_check_send_stall(state, 1)

      refute Map.has_key?(state.streams, 1)
      refute Map.has_key?(state.pending_send, 1)
      assert_received {:"$gen_cast", {:reset_stream, 1, @cancel}}
      assert {@rst_stream, 1, <<@cancel::32>>} in frames_written(client, codec_sock)
    end

    test "a queue that is still draining is left alone, and watched again",
         %{client: client, codec_sock: codec_sock} do
      state = state_with_streams(codec_sock, [1], inbound_send_timeout_ms: 150)
      state = upstream_data(state, 1, :binary.copy("x", 40_000))

      Process.sleep(80)
      # The client opens the stream's window by a frame: part of the queue
      # goes. (Less than a frame is not progress; see the drip-feed test.)
      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 1, 16_384})
      assert state.pending_send_bytes[1] == 40_000 - 16_384

      assert_receive {:send_stall_check, 1}, 1_000
      state = H2HolderCodec.test_check_send_stall(state, 1)

      assert Map.has_key?(state.streams, 1)
      refute Enum.any?(frames_written(client, codec_sock), &match?({@rst_stream, 1, _}, &1))

      # Nothing more drains: the next check ends it.
      assert_receive {:send_stall_check, 1}, 1_000
      state = H2HolderCodec.test_check_send_stall(state, 1)

      refute Map.has_key?(state.streams, 1)
    end

    test "the queues of a connection together stay under the connection cap",
         %{client: client, codec_sock: codec_sock} do
      state =
        state_with_streams(codec_sock, [1, 3, 5], max_pending_send_per_connection: 100_000)

      state =
        state
        |> upstream_data(1, :binary.copy("x", 40_000))
        |> upstream_data(3, :binary.copy("x", 40_000))
        |> upstream_data(5, :binary.copy("x", 40_000))

      assert Map.keys(state.streams) == [1, 3]
      assert state.pending_send_bytes == %{1 => 40_000, 3 => 40_000}
      assert_received {:"$gen_cast", {:reset_stream, 5, @cancel}}
      assert {@rst_stream, 5, <<@cancel::32>>} in frames_written(client, codec_sock)
    end

    # Each connection WINDOW_UPDATE used to pop and re-queue every queue, so
    # a client that held thousands of responses behind closed stream windows
    # made one 13-byte frame cost work in proportion to all of them, and
    # nothing counted the frame.
    test "a connection WINDOW_UPDATE passes over queues behind closed stream windows, and is charged for them",
         %{codec_sock: codec_sock} do
      sids = for n <- 0..599, do: 2 * n + 1

      state =
        state_with_streams(codec_sock, sids,
          control_frame_burst: 4,
          control_frame_refill_per_second: 0
        )

      state = Enum.reduce(sids, state, &upstream_data(&2, &1, "response"))
      queued = state.pending_send
      assert state.pending_send_total == 600 * byte_size("response")

      # 600 queues passed over are two frames of the allowance: the first
      # update spends two of four, the second the rest.
      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 0, 1})
      assert state.open?
      assert state.pending_send == queued

      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 0, 1})
      assert state.open?

      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 0, 1})
      refute state.open?
    end

    test "a page's worth of queues behind their windows is never charged, and an open one drains",
         %{client: client, codec_sock: codec_sock} do
      sids = [1, 3, 5]

      state =
        state_with_streams(codec_sock, sids,
          control_frame_burst: 1,
          control_frame_refill_per_second: 0
        )

      state = Enum.reduce(sids, state, &upstream_data(&2, &1, "response"))

      state =
        Enum.reduce(1..50, state, fn _, state ->
          H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 0, 1})
        end)

      assert state.open?

      # Stream 3's own window opens while the connection's is spent: nothing
      # goes; the connection's update lets it out.
      flow = state.flow
      state = %{state | flow: %{flow | connection_send: 0}}
      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 3, 100})
      assert state.pending_send_bytes[3] == byte_size("response")

      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 0, 100})
      assert state.pending_send_bytes[3] == 0
      assert state.pending_send_total == 2 * byte_size("response")
      assert {0x0, 3, "response"} in frames_written(client, codec_sock)
    end

    test "the connection cap is four times the stream cap" do
      assert H2HolderCodec.pending_send_caps() == %{
               per_stream: 16 * 1024 * 1024,
               per_connection: 64 * 1024 * 1024
             }
    end
  end
end
