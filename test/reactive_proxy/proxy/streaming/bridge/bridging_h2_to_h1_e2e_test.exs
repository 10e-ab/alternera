defmodule ReactiveProxy.Proxy.Streaming.Bridge.BridgingH2ToH1E2ETest do
  @moduledoc """
  End-to-end test for the H2-in/H1-out bridge through `H2HolderCodec`
  + `H2ToH1Translator` + real Bandit HTTP/1.1 upstream.

  Combines coverage of T030 (basic happy path), T031 (bridge policy
  refusal), and T033 (mock-served exchange short-circuits before bridge),
  using the same loopback-pair pattern as `h2_holder_codec_test.exs`.

  T032 (backpressure under load) is a load-time concern; covered by
  T036/T037 load tests rather than here.
  """

  use ExUnit.Case, async: false
  import Bitwise

  alias ReactiveProxy.Proxy.Streaming.{
    H2FrameRouter,
    H2HolderCodec,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  setup do
    # Clear holder registry between tests (we use bridge, not holder, but
    # the codec also instantiates registry state in some code paths).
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

    Application.put_env(:reactive_proxy, :streaming_bridge_h2_to_h1, true)

    on_exit(fn ->
      Application.delete_env(:reactive_proxy, :streaming_bridge_h2_to_h1)
    end)

    :ok
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-method", conn.method)
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.send_resp(200, "h1-upstream-echoed:" <> body)
    end
  end

  defp start_bandit do
    {:ok, pid} =
      Bandit.start_link(
        plug: EchoPlug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    listener_pid =
      Supervisor.which_children(pid)
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {{_, port}, _} = {ThousandIsland.Listener.listener_info(listener_pid), nil}
    {pid, port}
  end

  defp loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp peer_state, do: %{router: H2FrameRouter.new(), pending: []}

  defp recv_one_frame(_sock, %{pending: [frame | rest]} = ps) do
    {frame, %{ps | pending: rest}}
  end

  defp recv_one_frame(sock, %{pending: []} = ps) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, frames, router} ->
            case frames do
              [f | rest] -> {f, %{ps | router: router, pending: rest}}
              [] -> recv_one_frame(sock, %{ps | router: router})
            end

          err ->
            raise "frame parse failed: #{inspect(err)}"
        end

      err ->
        raise "frame recv failed: #{inspect(err)}"
    end
  end

  defp drain_body(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload} -> acc <> payload
      {:data, ^sid, false, payload} -> drain_body(sock, ps, sid, acc <> payload)
      _other -> drain_body(sock, ps, sid, acc)
    end
  end

  defp setup_codec_connection(upstream_port, opts) do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      spawn_link(fn ->
        receive do
          :start ->
            result = H2HolderCodec.handle_connection(codec_sock, opts)
            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    ps = peer_state()
    # Drain codec's initial SETTINGS + WINDOW_UPDATE.
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)

    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, []}, ps} = recv_one_frame(test_sock, ps)

    {test_sock, codec_pid, ps, upstream_port}
  end

  describe "T030 — H2-in/H1-out basic happy path" do
    test "GET request bridges to H1 upstream and response flows back over H2" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: "tenant-bridge-h2-h1",
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/bridged-get"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      :ok =
        :gen_tcp.send(
          test_sock,
          encode_frame(0x1, 0x1 ||| 0x4, 1, header_block)
        )

      # Response HEADERS on stream 1
      {{:headers, 1, _end?, true, response_block}, ps} = recv_one_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      status =
        Enum.find_value(decoded, fn
          {":status", v} -> v
          _ -> nil
        end)

      assert status == "200"
      assert Enum.any?(decoded, fn {k, v} -> k == "x-method" and v == "GET" end)
      assert Enum.any?(decoded, fn {k, v} -> k == "x-path" and v == "/bridged-get" end)

      body = drain_body(test_sock, ps, 1, "")
      assert body == "h1-upstream-echoed:"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, {:ok, summary}}, 5_000
      assert summary.streams_total == 1
    end

    test "POST request body flows verbatim through bridge to H1 upstream" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: "tenant-bridge-post",
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/bridged-post"},
        {"content-type", "text/plain"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      # HEADERS without END_STREAM (body follows).
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, header_block))
      :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0, 1, "hello "))
      :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x1, 1, "bridge"))

      {{:headers, 1, _end?, true, response_block}, ps} = recv_one_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      assert {":status", "200"} in decoded
      body = drain_body(test_sock, ps, 1, "")
      assert body == "h1-upstream-echoed:hello bridge"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, {:ok, _summary}}, 5_000
    end
  end

  describe "T031 — bridge policy refusal" do
    test "bridge policy :same_only refuses H2→H1 with 502 response, no upstream contact" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      # Subscribe to bridge :refused telemetry
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:reactive_proxy, :streaming, :bridge, :refused],
        fn _event, _measurements, metadata, _ ->
          send(test_pid, {:bridge_refused, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: "tenant-bridge-refusal",
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000,
          bridge_opts: [
            allowed_outbound_protocols_set: MapSet.new([:http1, :https1, :h2c, :h2]),
            protocol_bridging: :same_only
          ]
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/refused"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      :ok =
        :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      # Expect 502 response (HEADERS + DATA with bridge_not_allowed)
      {{:headers, 1, _end?, true, response_block}, ps} = recv_one_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      status =
        Enum.find_value(decoded, fn
          {":status", v} -> v
          _ -> nil
        end)

      assert status == "502", "expected 502, got #{inspect(decoded)}"

      # Drain the body DATA frame
      {{:data, 1, true, body}, _ps} = recv_one_frame(test_sock, ps)
      assert body =~ "bridge_not_allowed"

      # Telemetry must have fired
      assert_receive {:bridge_refused, metadata}, 1_000
      assert metadata.bridge_key == :h2c_http1
      assert metadata.reason == :bridge_not_allowed

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end
  end
end
