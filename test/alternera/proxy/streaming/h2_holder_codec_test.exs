defmodule Alternera.Proxy.Streaming.H2HolderCodecTest do
  # End-to-end test for the streaming H2 codec wired to the holder.
  # Real Bandit H2 upstream + a hand-rolled H2 client on a loopback
  # socket pair drives the codec.
  use ExUnit.Case, async: true

  alias Alternera.Proxy.StreamBudget

  alias Alternera.Proxy.Streaming.{
    H2ConnectionHolder,
    H2FrameRouter,
    H2HolderCodec,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  import Bitwise, only: [|||: 2]

  setup do
    # The request path reads settings/pipelines and the dial gets recorded.
    # Private ownership: the module is async, and the codec (started in the
    # test's tree), holder and bridge translator take on the test's
    # `$callers`, so the connections reach them.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)

    # Every tenant id is unique to its test, so no holder is shared with
    # another test; stop the holders this test's streams opened.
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

  defmodule HelloPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "hello from upstream")
    end
  end

  defmodule SlowPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      # Slow enough that the inbound stream is still open (entry in
      # `state.streams`, StreamBudget claim held) when the test fires
      # GOAWAY + RST_STREAM at the codec. The racing sends are local and
      # sub-millisecond, so 200ms is still a ~200x margin, and every test
      # using this plug pays the hold in full (in the async phase).
      Process.sleep(200)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "slow hello")
    end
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
      |> Plug.Conn.send_resp(200, "echo:" <> body)
    end
  end

  # Two-byte response body: the smallest payload that must be split when the
  # peer's send window is 1 (h2spec generic/2/2, F19).
  defmodule TwoBytePlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "ab")
    end
  end

  defmodule InformPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      # RFC 8297 Early Hints: an interim 103 HEADERS precedes the final
      # response on the same stream.
      conn = Plug.Conn.inform(conn, 103, [{"link", "</style.css>; rel=preload"}])

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "after interim")
    end
  end

  defp start_bandit(plug \\ HelloPlug) do
    {:ok, pid} =
      Bandit.start_link(
        plug: plug,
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
      end) || raise "listener not found in #{inspect(Supervisor.which_children(pid))}"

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

  # Read the next *content* frame (HEADERS / DATA / RST_STREAM / GOAWAY …),
  # transparently skipping the connection-management control frames a compliant
  # peer may interleave at any time: SETTINGS (the codec re-advertises
  # MAX_CONCURRENT_STREAMS whenever the shared StreamBudget changes — which
  # happens under full-suite load when other H2 tests churn the budget),
  # WINDOW_UPDATE, and PING. Without this, a stray SETTINGS landing between
  # request and response makes the strict `{{:headers, ...}, ps} =
  # recv_one_frame(...)` / `{:rst_stream, ...}` matches flake.
  defp recv_content_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, _ack, _}, ps} -> recv_content_frame(sock, ps)
      {{:window_update, _sid, _}, ps} -> recv_content_frame(sock, ps)
      {{:ping, _ack, _}, ps} -> recv_content_frame(sock, ps)
      other -> other
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  test "end-to-end: client → codec → holder → bandit upstream → back" do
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

    {test_sock, codec_sock} = loopback_pair()

    # Run the codec in a separate process; it'll loop reading from
    # codec_sock until the inbound side closes.
    parent = self()

    # Spawn the codec process but block it until we transfer socket
    # ownership; otherwise the codec's set_active(:once) would set
    # active mode while the test process still owns the socket, and
    # the first inbound frame messages would go to the test process
    # instead of the codec.
    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: "e2e-#{System.unique_integer([:positive])}",
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 10_000
              )

            send(parent, {:codec_done, result})
        end
      end)

    # Transfer ownership BEFORE telling the codec to start.
    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    Process.flag(:trap_exit, true)

    # We act as the H2 client on test_sock. The codec doesn't validate
    # the preface (caller's responsibility); skip it.
    # The codec sends its server SETTINGS frame as soon as it starts.
    ps = peer_state()
    {server_settings, ps} = recv_one_frame(test_sock, ps)
    assert {:settings, false, _kw} = server_settings

    # The codec also sends a connection-level WINDOW_UPDATE right after
    # SETTINGS to lift the recv window. Drain it.
    {server_window_update, ps} = recv_one_frame(test_sock, ps)
    assert {:window_update, 0, _increment} = server_window_update

    # Send our (client) SETTINGS frame (empty payload — defaults).
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    # Send SETTINGS ACK for the server's SETTINGS.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))

    # Read the codec's SETTINGS ACK for our SETTINGS.
    {settings_ack, ps} = recv_one_frame(test_sock, ps)
    assert {:settings, true, []} = settings_ack

    # Encode a request HEADERS block.
    client_hpack = H2HpackCodecPair.new(4096, 4096)

    request_headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", "/"},
      {"user-agent", "h2-holder-codec-test/1"}
    ]

    {:ok, header_block, _client_hpack} = H2HpackCodecPair.encode(client_hpack, request_headers)

    # Send HEADERS with END_STREAM | END_HEADERS on stream 1.
    :ok =
      :gen_tcp.send(
        test_sock,
        encode_frame(0x1, 0x1 ||| 0x4, 1, header_block)
      )

    # Read the response — expect HEADERS then DATA on stream 1.
    {response_headers, ps} = recv_content_frame(test_sock, ps)
    assert {:headers, 1, _end_stream?, true, response_block} = response_headers

    # Decode response headers using a fresh peer-side decoder seeded
    # with the same defaults as the codec's encoder.
    {:ok, decoded_response, _} =
      H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

    status =
      Enum.find_value(decoded_response, fn
        {":status", v} -> v
        _ -> false
      end)

    assert status == "200"

    # Read DATA frames until end_stream.
    body = drain_body(test_sock, ps, 1, "")

    assert body == "hello from upstream"

    # Close inbound — codec should exit cleanly.
    :gen_tcp.close(test_sock)

    assert_receive {:codec_done, {:ok, summary}}, 5_000
    assert summary.streams_total == 1
  end

  # The control ACKs the codec sends ahead of its ACK for a sentinel PING sent
  # last, sentinel excluded — ignoring the non-ACK SETTINGS the budget governor
  # may push at any time. Frames are answered in order, so once the sentinel's
  # ACK is in no earlier ACK can still be on its way.
  defp control_acks_through_sentinel(sock, ps) do
    :ok = :gen_tcp.send(sock, encode_frame(0x6, 0x0, 0, "sentinel"))
    control_acks_through_sentinel(sock, ps, [])
  end

  defp control_acks_through_sentinel(sock, ps, acc) do
    case Enum.split_while(acc, &(&1 != {:ping, true, "sentinel"})) do
      {before, [_sentinel | _]} ->
        {before, ps}

      {_, []} ->
        {:ok, bytes} = :gen_tcp.recv(sock, 0, 5_000)
        {:ok, frames, router} = H2FrameRouter.feed(ps.router, bytes)

        acks =
          Enum.filter(frames, &(match?({:settings, true, _}, &1) or match?({:ping, true, _}, &1)))

        control_acks_through_sentinel(sock, %{ps | router: router}, acc ++ acks)
    end
  end

  test "prefix control frames the dispatcher already answered are applied but not answered again" do
    # F13 (2026-08-23): `Http2Handler.attempt_streaming_forward` answers the
    # client's control frames during its HEADERS peek — SETTINGS+ACK (RFC
    # 9113 §6.5.3) and PING+ACK (RFC 7540 §6.7) — and hands the same bytes
    # to us inside `prefix_bytes` with `prefix_control_answered: true`. A
    # second ACK for either is a frame the client never asked for, so: none
    # for the replayed frames, exactly one for the next SETTINGS live.
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    # MAX_FRAME_SIZE 20_000 — a value we can observe being applied: the
    # codec clamps its peer_max_frame_size from it and exposes it in the
    # close summary's client_settings.
    prefix_settings = encode_frame(0x4, 0x0, 0, <<0x5::16, 20_000::32>>)
    prefix_ping = encode_frame(0x6, 0x0, 0, "peekping")

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: "prefix-settings-acked-tenant",
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 10_000,
                prefix_bytes: prefix_settings <> prefix_ping,
                prefix_control_answered: true
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)
    Process.flag(:trap_exit, true)

    ps = peer_state()
    {server_settings, ps} = recv_one_frame(test_sock, ps)
    assert {:settings, false, _} = server_settings
    {server_window_update, ps} = recv_one_frame(test_sock, ps)
    assert {:window_update, 0, _} = server_window_update

    # The replayed prefix SETTINGS and PING must produce NO ACK.
    {acks, ps} = control_acks_through_sentinel(test_sock, ps)

    assert acks == [],
           "the dispatcher already answered the prefix control frames; codec sent #{inspect(acks)}"

    # Live control frames after the prefix are answered exactly once each.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x6, 0x0, 0, "liveping"))
    {acks, _ps} = control_acks_through_sentinel(test_sock, ps)
    assert acks == [{:settings, true, []}, {:ping, true, "liveping"}]

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, summary}}, 5_000

    # ...and the prefix frame was still APPLIED, not just skipped.
    assert summary.client_settings[:max_frame_size] == 20_000
  end

  test "registers for StreamBudget updates and re-advertises MAX_CONCURRENT_STREAMS on push" do
    # No upstream needed: the codec registers + handles the governor push
    # entirely on the inbound side.
    {test_sock, codec_sock} = loopback_pair()
    parent = self()
    tenant_id = "budget-governor-#{System.unique_integer([:positive])}"

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: tenant_id,
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 10_000
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    Process.flag(:trap_exit, true)

    # Drain the codec's initial SETTINGS + connection WINDOW_UPDATE.
    ps = peer_state()
    {{:settings, false, initial_kw}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)
    initial_max = Keyword.get(initial_kw, :max_concurrent_streams)

    # Start LOW: the initial advertised value is the conservative floor (10),
    # well below the 128 ceiling — so a many-connection burst can't overrun the
    # budget on the first SETTINGS frame.
    assert initial_max == 10

    # Part 2: the codec joined the per-tenant StreamBudget broadcast registry.
    registered =
      Alternera.Http2HandlerRegistry
      |> Registry.lookup(tenant_id)
      |> Enum.map(fn {pid, _} -> pid end)

    assert codec_pid in registered

    # Part 3: the governor grows this connection toward its fair share (headroom).
    send(codec_pid, {:stream_budget_update, 100})

    {{:settings, false, grow_kw}, ps} = recv_one_frame(test_sock, ps)
    assert Keyword.get(grow_kw, :max_concurrent_streams) == 100

    # ...and shrinks it back under pressure.
    send(codec_pid, {:stream_budget_update, 4})

    {{:settings, false, shrink_kw}, _ps} = recv_one_frame(test_sock, ps)
    assert Keyword.get(shrink_kw, :max_concurrent_streams) == 4

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, _}, 2_000
  end

  test "interim 1xx HEADERS are forwarded to the client before the final response (W7.9)" do
    {bandit_sup, upstream_port} = start_bandit(InformPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: "interim-tenant",
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 10_000
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    Process.flag(:trap_exit, true)

    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, []}, ps} = recv_one_frame(test_sock, ps)

    client_hpack = H2HpackCodecPair.new(4096, 4096)

    request_headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", "/"},
      {"user-agent", "h2-holder-codec-interim-test/1"}
    ]

    {:ok, header_block, _client_hpack} = H2HpackCodecPair.encode(client_hpack, request_headers)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

    # First HEADERS on stream 1: the interim 103, forwarded verbatim,
    # WITHOUT END_STREAM. HPACK is stateful per connection — the same
    # client decoder must decode both blocks in arrival order.
    {interim, ps} = recv_content_frame(test_sock, ps)
    assert {:headers, 1, false, true, interim_block} = interim

    decoder = H2HpackCodecPair.new(4096, 4096)
    {:ok, interim_decoded, decoder} = H2HpackCodecPair.decode(decoder, interim_block)

    assert {":status", "103"} in interim_decoded

    assert Enum.any?(interim_decoded, fn {k, v} ->
             k == "link" and v =~ "rel=preload"
           end)

    # Then the final 200 HEADERS + DATA.
    {final, ps} = recv_content_frame(test_sock, ps)
    assert {:headers, 1, _end_stream?, true, final_block} = final
    {:ok, final_decoded, _decoder} = H2HpackCodecPair.decode(decoder, final_block)
    assert {":status", "200"} in final_decoded

    body = drain_body(test_sock, ps, 1, "")
    assert body == "after interim"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 5_000
  end

  test "interim_response_head?/1 — 1xx routing predicate (W7.9)" do
    assert H2HolderCodec.interim_response_head?([{":status", "100"}])
    assert H2HolderCodec.interim_response_head?([{":status", "103"}, {"link", "<x>"}])
    refute H2HolderCodec.interim_response_head?([{":status", "200"}])
    refute H2HolderCodec.interim_response_head?([{":status", "999"}])
    # Trailers / malformed blocks carry no :status — never interim.
    refute H2HolderCodec.interim_response_head?([{"x-checksum", "abc"}])
    refute H2HolderCodec.interim_response_head?([])
  end

  test "stale-connection reaper (Process.exit :timeout) is handled as a clean reap, not a fault" do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: "reaper-#{System.unique_integer([:positive])}",
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                # High codec-internal idle timeout so the codec's own `after`
                # clause can't fire first — we want to exercise the external
                # ConnectionTracker reap path.
                idle_timeout_ms: 60_000
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    # Drain the codec's initial SETTINGS + connection WINDOW_UPDATE so we
    # know it has reached the idle receive loop and is blocked on `receive`.
    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, _ps} = recv_one_frame(test_sock, ps)

    Process.flag(:trap_exit, true)

    # Simulate `ConnectionTracker.cleanup_stale/0`: it reaps an idle inbound
    # connection with `Process.exit(handler_pid, :timeout)`. Because the codec
    # traps exits, this lands as `{:EXIT, _, :timeout}` and must be treated as
    # a routine reap — a clean `{:ok, summary}` with no `[error]`/stacktrace
    # crash.
    Process.exit(codec_pid, :timeout)

    assert_receive {:codec_done, {:ok, summary}}, 5_000
    assert summary.close_reason == :stale_timeout
    # The codec returned normally rather than crashing on the trapped exit.
    refute_received {:codec_done, {:error, _}}

    :gen_tcp.close(test_sock)
  end

  # Async SETTINGS frames (e.g. the StreamBudget governor growing/shrinking this
  # connection's MAX_CONCURRENT_STREAMS) can arrive at any point per RFC 7540
  # §6.5; skip them when a test is waiting for a specific response frame.
  defp recv_non_settings_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, _ack, _kw}, ps} -> recv_non_settings_frame(sock, ps)
      result -> result
    end
  end

  defp drain_body(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload, _} -> acc <> payload
      {:data, ^sid, false, payload, _} -> drain_body(sock, ps, sid, acc <> payload)
      _other -> drain_body(sock, ps, sid, acc)
    end
  end

  # Run a single H2 client through a fresh codec connected to the
  # given upstream port. Returns once the response body is read.
  defp run_one_client(upstream_port, tenant_id) do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: tenant_id,
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 10_000
              )

            send(parent, {:codec_done, self(), result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, _}, ps} = recv_one_frame(test_sock, ps)

    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", "/"}
    ]

    {:ok, hb, _} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    {{:headers, 1, _, true, _block}, ps} = recv_content_frame(test_sock, ps)
    body = drain_body(test_sock, ps, 1, "")

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, ^codec_pid, {:ok, _summary}}, 5_000

    body
  end

  test "FR-017 invariant: two inbound clients to same upstream share one holder" do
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

    Process.flag(:trap_exit, true)

    # First client establishes the holder.
    tenant_id = "shared-#{System.unique_integer([:positive])}"
    body1 = run_one_client(upstream_port, tenant_id)
    assert body1 == "hello from upstream"

    # Snapshot the registry — exactly one holder for the upstream key.
    # 5-tuple key: trailing `false` is the feature-026 reverse_trusted? element
    # (false = normal/forward path).
    key = {tenant_id, "127.0.0.1", upstream_port, :http, false, nil, 0}
    holders_after_first = Registry.lookup(H2HolderRegistry, key)
    assert length(holders_after_first) == 1
    [{holder_pid_1, _}] = holders_after_first

    # Second client to the same upstream: codec is brand new, but
    # acquire/5 should find the existing holder and reuse it.
    body2 = run_one_client(upstream_port, tenant_id)
    assert body2 == "hello from upstream"

    holders_after_second = Registry.lookup(H2HolderRegistry, key)
    assert length(holders_after_second) == 1
    [{holder_pid_2, _}] = holders_after_second

    # **The load-bearing assertion**: same holder pid both times.
    # This is the FR-017 invariant — the no-pool 1:1 model that was
    # causing browsing instability is fixed.
    assert holder_pid_1 == holder_pid_2

    # And the holder's stream counter reflects both requests.
    {:ok, %{open_streams: 0}} = H2ConnectionHolder.capacity(holder_pid_1)
  end

  test "StreamBudget exhaustion: codec sends RST_STREAM(REFUSED_STREAM=0x7) without contacting upstream" do
    # Saturate the tenant's StreamBudget by direct claim calls, then
    # run an inbound HEADERS through the codec. The codec must RST
    # the stream — and crucially, never call H2ConnectionHolder.acquire.
    # We verify the latter by NOT starting any upstream — if acquire
    # were called, it'd try to connect to a non-existent host and fail
    # with a different error (likely :econnrefused).
    tenant_id = "budget-test-#{System.unique_integer([:positive])}"

    # Saturate the budget. The default starting budget is small enough
    # that a few claims will exhaust it; we'll claim until we get
    # `:budget_exhausted`, then release a couple to be sure we're at the
    # boundary.
    saturate_loop = fn loop, n ->
      case StreamBudget.claim_stream(tenant_id) do
        :ok -> loop.(loop, n + 1)
        {:error, :budget_exhausted} -> n
      end
    end

    claimed_count = saturate_loop.(saturate_loop, 0)
    assert claimed_count > 0, "could not claim any budget — test setup wrong"

    on_exit(fn ->
      # Release everything we claimed so the budget recovers for other tests.
      Enum.each(1..claimed_count, fn _ ->
        StreamBudget.release_stream(tenant_id)
      end)
    end)

    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: tenant_id,
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 5_000
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    # Standard handshake.
    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, _}, ps} = recv_one_frame(test_sock, ps)

    # Send a request HEADERS for an upstream that DOES NOT EXIST. If the
    # codec routes through acquire/5, we'd get a connect failure (:econnrefused).
    # If it correctly checks StreamBudget first, we get RST_STREAM(0x7).
    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:1"},
        {":path", "/"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    {frame, _ps} = recv_content_frame(test_sock, ps)

    assert {:rst_stream, 1, 7} = frame,
           "expected RST_STREAM(REFUSED_STREAM), got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 3_000
  end

  test "forbidden octet (CR/LF) in a request header: codec RST_STREAM(PROTOCOL_ERROR=0x1) without contacting upstream" do
    # RFC 9113 §8.2.1: CR/LF/NUL in a field value is malformed. On the direct
    # H2→H2 holder path a poisoned value would be HPACK-re-encoded onto the
    # SHARED upstream connection and GOAWAY every other tenant's stream. The
    # codec must refuse this one stream with PROTOCOL_ERROR *before* acquire —
    # verified by pointing at a nonexistent upstream: if acquire ran we'd get a
    # 502 HEADERS from the connect failure, not an RST_STREAM(0x1).
    tenant_id = "octet-test-#{System.unique_integer([:positive])}"

    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: tenant_id,
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 5_000
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, _}, ps} = recv_one_frame(test_sock, ps)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:1"},
        {":path", "/"},
        {"x-evil", "a\r\nx-injected: 1"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    {frame, _ps} = recv_content_frame(test_sock, ps)

    assert {:rst_stream, 1, 1} = frame,
           "expected RST_STREAM(PROTOCOL_ERROR), got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 3_000
  end

  # Pin one key of an app-env keyword section for this test's process tree
  # (`ScopedEnv`). `Defaults.pool_defaults/0` reads `:outbound`/`:inbound`
  # through it, so this reaches the translator's `read_timeout_ms` and the
  # rate floor without a tenant row.
  defp pin_env(section, key, value) do
    current = Alternera.ScopedEnv.get(section, [])
    Alternera.ScopedEnv.put_test_override(section, Keyword.put(current, key, value))
  end

  # `drain_body/4` drops the peer state; this keeps it so the frame AFTER the
  # body (the RST_STREAM) can be read.
  defp drain_body_keep_state(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload, _} -> {acc <> payload, ps}
      {:data, ^sid, false, payload, _} -> drain_body_keep_state(sock, ps, sid, acc <> payload)
      _other -> drain_body_keep_state(sock, ps, sid, acc)
    end
  end

  # The next frame addressed to `sid`, skipping connection-level frames.
  defp next_frame_for(sock, ps, sid) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:rst_stream, ^sid, _code} -> frame
      {:headers, ^sid, _, _, _} -> frame
      {:data, ^sid, _, _, _} -> frame
      _other -> next_frame_for(sock, ps, sid)
    end
  end

  # Pin the app-env bridge tri-state for this test's process tree. The tenant
  # ids used are random/unknown, so `SettingsCache.get_settings/1` returns
  # `%{}` and the codec falls back to this value (read through `ScopedEnv`).
  defp put_bridge_setting(value) do
    Alternera.ScopedEnv.put_test_override(:streaming_bridge_h2_to_h1, value)
  end

  defp start_codec(upstream_scheme, tenant_id, extra_opts \\ []) do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(
                codec_sock,
                Keyword.merge(
                  [
                    tenant_id: tenant_id,
                    client_ip: "127.0.0.1",
                    upstream_scheme: upstream_scheme,
                    idle_timeout_ms: 10_000
                  ],
                  extra_opts
                )
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    # Standard handshake.
    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, _}, ps} = recv_one_frame(test_sock, ps)

    {test_sock, ps}
  end

  defp response_status(block) do
    {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)

    Enum.find_value(decoded, fn
      {":status", v} -> v
      _ -> false
    end)
  end

  test "BUG 1: request trailers on a bridged stream forward to the translator (no connection crash)" do
    # :force_on routes the stream through the H2→H1 bridge translator —
    # the stream entry carries `handle: nil` + `bridge_translator`. Before
    # the fix, trailing HEADERS hit `H2ConnectionHolder.send_trailers(nil, _)`
    # → FunctionClauseError → the WHOLE inbound connection died.
    put_bridge_setting(:force_on)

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

    Process.flag(:trap_exit, true)

    tenant_id = "bridge-trailers-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    client_hpack = H2HpackCodecPair.new(4096, 4096)

    {:ok, hb, client_hpack} =
      H2HpackCodecPair.encode(client_hpack, [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/"},
        {"content-type", "text/plain"},
        {"trailer", "x-checksum"}
      ])

    # HEADERS without END_STREAM, then DATA without END_STREAM, then
    # trailing HEADERS with END_STREAM.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, hb))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x0, 1, "ping"))

    {:ok, trailer_block, _client_hpack} =
      H2HpackCodecPair.encode(client_hpack, [{"x-checksum", "abc123"}])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, trailer_block))

    # The bridged exchange must complete: 200 + body from the H1 upstream.
    {{:headers, 1, _es?, true, block}, ps} = recv_content_frame(test_sock, ps)
    assert response_status(block) == "200"
    assert drain_body(test_sock, ps, 1, "") == "hello from upstream"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, summary}}, 5_000
    assert summary.streams_total == 1
  end

  test "a request body dripped in under the rate floor is answered 408, then RST_STREAM(NO_ERROR)" do
    # :force_on routes the stream through the H2→H1 bridge translator, whose
    # request-body loop reads under `BodyRateFloor`. A 300ms idle window and
    # a floor no drip can meet; the client lands one byte every 150ms — always
    # inside the idle window, so only the floor can refuse it. RFC 9113 §8.1:
    # the synthesized 408 comes first, then RST_STREAM(NO_ERROR) asks the
    # client to stop uploading without discarding the response.
    put_bridge_setting(:force_on)
    pin_env(:outbound, :read_timeout_ms, 300)
    pin_env(:inbound, :body_min_rate_bytes_per_sec, 1_000_000)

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

    Process.flag(:trap_exit, true)

    tenant_id = "bridge-rate-floor-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _client_hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/upload"},
        {"content-type", "text/plain"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, hb))

    drip =
      spawn(fn ->
        Enum.each(1..40, fn _ ->
          :gen_tcp.send(test_sock, encode_frame(0x0, 0x0, 1, "a"))
          Process.sleep(150)
        end)
      end)

    {{:headers, 1, false, true, block}, ps} = recv_content_frame(test_sock, ps)
    assert response_status(block) == "408"

    {body, ps} = drain_body_keep_state(test_sock, ps, 1, "")
    assert body =~ "below the minimum rate"

    # The reset that follows the complete response must be NO_ERROR (0x0) —
    # any other code lets the client discard the 408 it was just given.
    assert {:rst_stream, 1, 0x0} = next_frame_for(test_sock, ps, 1)

    Process.exit(drip, :kill)
    :gen_tcp.close(test_sock)
  end

  # The H1 door and the direct H2 path answer an unreachable upstream with a
  # 502; the bridge reset the stream (INTERNAL_ERROR) instead, which a client
  # sees as a nameless stream error. Seen at the reverse door, 2026-10-16.
  test "a refused dial on a bridged stream is answered 502, not reset" do
    put_bridge_setting(:force_on)

    {:ok, probe} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, closed_port} = :inet.port(probe)
    :ok = :gen_tcp.close(probe)

    Process.flag(:trap_exit, true)

    tenant_id = "bridge-refused-dial-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _client_hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{closed_port}"},
        {":path", "/unreachable"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x5, 1, hb))

    {{:headers, 1, false, true, block}, ps} = recv_content_frame(test_sock, ps)
    assert response_status(block) == "502"

    {body, _ps} = drain_body_keep_state(test_sock, ps, 1, "")
    assert body =~ "Upstream connect failed for 127.0.0.1:#{closed_port} - connection refused"

    :gen_tcp.close(test_sock)
  end

  # A disabled bridge answers what every policy refusal answers
  # (`BridgePolicy.refusal_status/0`): 502 naming it, as the H1 pool answers
  # the same setting, recorded as a policy refusal. A reverse site
  # with a plaintext upstream is a condition the bridge engages on, so
  # `:disabled` turns it into the refusal; nothing is dialled.
  test "a disabled bridge refuses with 502 bridge_not_allowed" do
    put_bridge_setting(:disabled)
    Process.flag(:trap_exit, true)

    tenant_id = "bridge-disabled-#{System.unique_integer([:positive])}"

    {test_sock, ps} =
      start_codec(:http, tenant_id,
        reverse: %{
          site_id: Ecto.UUID.generate(),
          fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: 9},
          host_header_policy: :preserve,
          forward_headers: true
        }
      )

    {:ok, hb, _client_hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        # No `:authority`: the stream is routed by the connection's pinned site.
        {":path", "/disabled"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x5, 1, hb))

    {{:headers, 1, false, true, block}, ps} = recv_content_frame(test_sock, ps)
    assert response_status(block) == "502"

    {body, _ps} = drain_body_keep_state(test_sock, ps, 1, "")
    assert body =~ "Protocol bridge not allowed for this tenant (bridge_not_allowed)"

    :gen_tcp.close(test_sock)
  end

  test "BUG 2: :disabled bridge setting does not refuse the H2→H2 holder path" do
    # `:disabled` is a bridge kill-switch — it must only refuse streams for
    # which the bridge would actually be the selected path. With H2 outbound
    # allowed (tenant defaults), the holder path is viable and the request
    # must succeed. Before the fix every inbound H2 stream got a 502
    # "bridge_not_allowed".
    put_bridge_setting(:disabled)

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

    Process.flag(:trap_exit, true)

    tenant_id = "disabled-holder-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    {{:headers, 1, _es?, true, block}, ps} = recv_content_frame(test_sock, ps)
    assert response_status(block) == "200"
    assert drain_body(test_sock, ps, 1, "") == "hello from upstream"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 5_000
  end

  test "a brutally-killed holder RSTs its streams promptly instead of stranding them (W8.6)" do
    # Holders are supervisor children — not linked to the codec — and a
    # `:kill` skips the orderly `{:closed, _}` broadcast. Pre-fix the codec
    # never learned the holder died: the client's stream hung until the
    # inbound idle timeout. The monitor's :DOWN routes through the same
    # scoped abort as the orderly close.
    {bandit_sup, upstream_port} = start_bandit(SlowPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Process.flag(:trap_exit, true)
    tenant_id = "holder-kill-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    # Wait for the holder to come up, then kill it brutally.
    key = {tenant_id, "127.0.0.1", upstream_port, :http, false, nil, 0}

    holder =
      Enum.reduce_while(1..100, nil, fn _, _ ->
        case Registry.lookup(Alternera.Proxy.Streaming.H2HolderRegistry, key) do
          [{pid, _} | _] -> {:halt, pid}
          [] -> Process.sleep(20) && {:cont, nil}
        end
      end)

    assert is_pid(holder), "holder never registered"
    Process.exit(holder, :kill)

    # The stream must be answered promptly — well before SlowPlug's 500ms
    # response or any idle timeout. Depending on where the kill lands, the
    # codec either RSTs an established stream (:DOWN through the scoped
    # abort) or, when the holder died before the stream was fully
    # established upstream, answers 502. Both are prompt; the pre-fix bug
    # was the stream HANGING.
    {frame, _ps} = recv_content_frame(test_sock, ps)

    case frame do
      {:rst_stream, 1, _code} ->
        :ok

      {:headers, 1, _end_stream, _end_headers, _header_block} ->
        # The 502 error response. Don't assert on the header block bytes —
        # they are raw HPACK and HPAX may Huffman-encode ":status 502". Any
        # response on stream 1 proves the stream was answered, not stranded.
        :ok

      other ->
        flunk(
          "expected a prompt RST or 502 for the killed holder's stream, got: #{inspect(other)}"
        )
    end

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 5_000
  end

  test "client GOAWAY drains in-flight streams instead of aborting them (W8.10)" do
    # RFC 9113 §6.8: a client's GOAWAY announces shutdown, but its in-flight
    # requests remain valid — the connection closes once they complete.
    # Pre-fix the codec tore everything down immediately, truncating
    # responses the client was still waiting for.
    {bandit_sup, upstream_port} = start_bandit(SlowPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Process.flag(:trap_exit, true)
    tenant_id = "goaway-drain-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    # GOAWAY(NO_ERROR) while SlowPlug still holds the response.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x7, 0, 0, <<0::1, 1::31, 0::32>>))

    # The in-flight response must still arrive in full.
    {frame, ps} = recv_non_settings_frame(test_sock, ps)
    assert {:headers, 1, false, true, block} = frame

    {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)
    assert {":status", "200"} in decoded

    assert drain_body(test_sock, ps, 1, "") == "slow hello"

    # …and the codec closes once the drain completes.
    assert_receive {:codec_done, {:ok, summary}}, 5_000
    assert summary.close_reason == :inbound_goaway

    :gen_tcp.close(test_sock)
  end

  test "new streams after a client GOAWAY are refused while in-flight ones drain (W8.10)" do
    {bandit_sup, upstream_port} = start_bandit(SlowPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Process.flag(:trap_exit, true)
    tenant_id = "goaway-refuse-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    client_hpack = H2HpackCodecPair.new(4096, 4096)

    encode_req = fn hpack ->
      {:ok, hb, hpack} =
        H2HpackCodecPair.encode(hpack, [
          {":method", "GET"},
          {":scheme", "http"},
          {":authority", "127.0.0.1:#{upstream_port}"},
          {":path", "/"}
        ])

      {hb, hpack}
    end

    {hb1, client_hpack} = encode_req.(client_hpack)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb1))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x7, 0, 0, <<0::1, 1::31, 0::32>>))

    # A stream opened AFTER the client's own GOAWAY gets refused.
    {hb3, _client_hpack} = encode_req.(client_hpack)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 3, hb3))

    # SlowPlug holds stream 1's response for 500ms, so the refusal arrives
    # first.
    {frame, ps} = recv_non_settings_frame(test_sock, ps)
    assert {:rst_stream, 3, 0x7} = frame

    # Stream 1 still completes.
    {frame, ps} = recv_non_settings_frame(test_sock, ps)
    assert {:headers, 1, false, true, _block} = frame
    assert drain_body(test_sock, ps, 1, "") == "slow hello"

    assert_receive {:codec_done, {:ok, %{close_reason: :inbound_goaway} = codec_summary}},
                   5_000

    # The refusal is counted per connection (operator visibility on the
    # inbound_connections row — refused streams never become exchanges).
    assert codec_summary.streams_refused == 1
    assert codec_summary.streams_refused_reasons == %{"client_goaway" => 1}

    :gen_tcp.close(test_sock)
  end

  test "BUG 5: RST_STREAM after GOAWAY in the same batch does not double-release the stream budget" do
    {bandit_sup, upstream_port} = start_bandit(SlowPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Process.flag(:trap_exit, true)

    tenant_id = "goaway-rst-#{System.unique_integer([:positive])}"

    # Sentinel claim: with one extra claim held by the test, a double release
    # (close/2 cleanup + the stale-entry RST_STREAM release) drops the active
    # count to 0; a single release leaves it at exactly 1. (The ETS counter
    # floors at 0, so without the sentinel a double release is invisible.)
    :ok = StreamBudget.claim_stream(tenant_id)
    on_exit(fn -> StreamBudget.release_stream(tenant_id) end)

    {test_sock, _ps} = start_codec(:http, tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    # Wait until the codec has opened the upstream stream (claimed budget:
    # sentinel + stream = 2). SlowPlug keeps the response pending so the
    # stream entry stays in `state.streams`.
    wait_for_active = fn expected ->
      Enum.reduce_while(1..100, :timeout, fn _, _ ->
        case StreamBudget.get_budget(tenant_id) do
          {^expected, _limit} -> {:halt, :ok}
          _ -> Process.sleep(20) && {:cont, :timeout}
        end
      end)
    end

    assert wait_for_active.(2) == :ok

    # GOAWAY(NO_ERROR) + RST_STREAM(CANCEL) for the open stream in ONE send →
    # one feed batch. close/2 (GOAWAY) cleans up + releases the claim; the
    # RST_STREAM that follows must be a no-op, not a second release / a
    # duplicate exchange recording.
    goaway = encode_frame(0x7, 0, 0, <<0::1, 0::31, 0::32>>)
    rst = encode_frame(0x3, 0, 1, <<0x8::32>>)
    :ok = :gen_tcp.send(test_sock, goaway <> rst)

    assert_receive {:codec_done, {:ok, summary}}, 5_000
    assert summary.close_reason == :inbound_goaway

    # Exactly ONE release happened: only the sentinel claim remains.
    assert {1, _limit} = StreamBudget.get_budget(tenant_id)

    :gen_tcp.close(test_sock)
  end

  test "request DATA forwards upstream via the async send path (POST echo e2e)" do
    # FIX 2 pin: per-DATA-frame request-body forwarding now uses
    # `H2ConnectionHolder.send_data_async/3` (cast) instead of a synchronous
    # call. The body must still arrive at the upstream intact and ordered
    # across multiple DATA frames, with the END_STREAM on the last.
    {bandit_sup, upstream_port} = start_bandit(EchoPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Process.flag(:trap_exit, true)

    tenant_id = "async-echo-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/"},
        {"content-type", "text/plain"}
      ])

    # HEADERS (no END_STREAM), then two DATA frames; END_STREAM on the last.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, hb))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x0, 1, "ping-"))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x1, 1, "pong"))

    {{:headers, 1, _es?, true, block}, ps} = recv_content_frame(test_sock, ps)
    assert response_status(block) == "200"
    assert drain_body(test_sock, ps, 1, "") == "echo:ping-pong"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, summary}}, 5_000
    assert summary.streams_total == 1
  end

  test "different tenants targeting the same upstream get different holders" do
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

    Process.flag(:trap_exit, true)

    # Two clients, two distinct tenant ids. Same host:port. Should
    # get two distinct holders — tenant isolation is structural.
    _ = run_one_client(upstream_port, "tenant-A")
    _ = run_one_client(upstream_port, "tenant-B")

    [{holder_a, _}] =
      Registry.lookup(
        H2HolderRegistry,
        {"tenant-A", "127.0.0.1", upstream_port, :http, false, nil, 0}
      )

    [{holder_b, _}] =
      Registry.lookup(
        H2HolderRegistry,
        {"tenant-B", "127.0.0.1", upstream_port, :http, false, nil, 0}
      )

    assert holder_a != holder_b
  end

  # ── F19 — the send window is all-or-nothing ────────────────────────────
  #
  # RFC 9113 §6.9.1: a sender MUST NOT send a flow-controlled frame longer
  # than the space available — it does NOT say to wait until the whole chunk
  # fits. `try_send_data_chunks/4` sized every chunk by `max_frame_size`
  # alone and asked `consume_send/3` for exactly that, so a 1-byte window
  # queued the entire body and the peer got HEADERS and then silence.
  # h2spec `generic/2/2`, `generic/2/3`, `http2/6.5.3/1`, `6.9.1/1`, `6.9.2/1`
  # all measure exactly this shape.
  test "F19: a DATA chunk is clamped to the available send window (h2spec generic/2/2)" do
    {bandit_sup, upstream_port} = start_bandit(TwoBytePlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    tenant_id = "f19-window-clamp-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    # SETTINGS_INITIAL_WINDOW_SIZE (0x4) = 1: every stream we open from here
    # carries a one-byte send window.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<0x4::16, 1::32>>))

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    {headers, ps} = recv_content_frame(test_sock, ps)
    assert {:headers, 1, false, true, block} = headers
    assert response_status(block) == "200"

    # The window allows one byte, so one byte must go out — not the whole
    # two-byte body, and not nothing.
    {first, ps} = recv_content_frame(test_sock, ps)

    assert {:data, 1, false, "a", _} = first,
           "expected a clamped 1-byte DATA frame, got: #{inspect(first)}"

    # Credit one more byte; the remainder follows with END_STREAM.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x8, 0, 1, <<0::1, 1::31>>))

    {second, _ps} = recv_content_frame(test_sock, ps)

    assert {:data, 1, true, "b", _} = second,
           "expected the remaining byte with END_STREAM, got: #{inspect(second)}"

    :gen_tcp.close(test_sock)
  end

  # ── F22 — request validation on the DIRECT H2→H2 path ──────────────────
  #
  # The bridge's validator never ran here: `do_open_holder_stream/8` scanned
  # for forbidden octets and called itself "the missing parity guard". A
  # connection-specific field is the one with teeth — RFC 9113 §8.2.2 forbids
  # it, and re-encoding it onto the SHARED upstream holder invites a
  # connection-level error that RSTs every other tenant stream on it. Pointing
  # at a dead upstream (127.0.0.1:1) proves the refusal happens BEFORE acquire:
  # if it did not, the answer would be a 502 HEADERS, not RST_STREAM.
  test "F22: `connection` on the direct H2→H2 path is refused before acquire (h2spec 8.1.2.2/1)" do
    tenant_id = "f22-direct-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:1"},
        {":path", "/"},
        {"connection", "keep-alive"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    {frame, _ps} = recv_content_frame(test_sock, ps)

    assert {:rst_stream, 1, 1} = frame,
           "expected RST_STREAM(PROTOCOL_ERROR) before any upstream dial, got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 3_000
  end

  test "F22: an uppercase field name on the direct H2→H2 path is refused (h2spec 8.1.2/1)" do
    tenant_id = "f22-upper-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:1"},
        {":path", "/"},
        {"X-Test", "1"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb))

    {frame, _ps} = recv_content_frame(test_sock, ps)
    assert {:rst_stream, 1, 1} = frame, "got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 3_000
  end

  # RFC 9113 §8.1: a second HEADERS block is the trailer section and MUST carry
  # END_STREAM. Without it this is a second REQUEST head on an open stream —
  # h2spec `http2/8.1/1`, which the codec served with a normal 200 because
  # `Map.has_key?(state.streams, sid)` routed it to the trailer path
  # unconditionally. SlowPlug keeps the stream open long enough for the second
  # HEADERS to land before the response does.
  test "F22: a second HEADERS without END_STREAM is refused (h2spec 8.1/1)" do
    {bandit_sup, upstream_port} = start_bandit(SlowPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    tenant_id = "f22-second-headers-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    headers = [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", "/"}
    ]

    {:ok, hb, hpack} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)
    # END_HEADERS only: the request body is still to come, so the stream stays
    # open and tracked.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, hb))

    {:ok, hb2, _} = H2HpackCodecPair.encode(hpack, [{"x-late", "1"}])
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, hb2))

    {frame, _ps} = recv_content_frame(test_sock, ps)

    assert {:rst_stream, 1, 1} = frame,
           "expected RST_STREAM(PROTOCOL_ERROR) for a trailer block without END_STREAM, got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
  end

  # ── F23, idle half — frames on a stream that was never opened ──────────
  #
  # RFC 9113 §5.1: a stream is idle until a HEADERS opens it, and any other
  # frame on it is a CONNECTION error of type PROTOCOL_ERROR. Every one of
  # these was absorbed: DATA on an unknown stream was dropped, RST_STREAM's
  # `:error` branch was a no-op, WINDOW_UPDATE on an untracked stream was
  # ignored on purpose, and HEADERS on a lower id was decoded and discarded by
  # a recorded choice. An EVEN id above the highest was not checked at all —
  # it was served as a real request.
  defp idle_frame_goaway_test(frame_bytes, label) do
    tenant_id = "f23-idle-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    :ok = :gen_tcp.send(test_sock, frame_bytes)

    {frame, _ps} = recv_content_frame(test_sock, ps)

    assert {:goaway, _last, 1, _debug} = frame,
           "#{label}: expected GOAWAY(PROTOCOL_ERROR), got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
  end

  test "F23: DATA on an idle stream is a connection error (h2spec 5.1/1)" do
    idle_frame_goaway_test(encode_frame(0x0, 0x0, 1, "hello"), "DATA on idle stream 1")
  end

  test "F23: RST_STREAM on an idle stream is a connection error (h2spec 5.1/2, 6.4/2)" do
    idle_frame_goaway_test(encode_frame(0x3, 0x0, 1, <<8::32>>), "RST_STREAM on idle stream 1")
  end

  test "F23: WINDOW_UPDATE on an idle stream is a connection error (h2spec 5.1/3)" do
    idle_frame_goaway_test(
      encode_frame(0x8, 0x0, 1, <<0::1, 100::31>>),
      "WINDOW_UPDATE on idle stream 1"
    )
  end

  test "F23: HEADERS on an EVEN stream id is a connection error (h2spec 5.1.1/1)" do
    # Not merely re-routed: before this, an even id above the highest seen was
    # dispatched as a real request — an upstream stream opened and a
    # StreamBudget claim burned for a stream only a server may initiate.
    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:1"},
        {":path", "/"}
      ])

    idle_frame_goaway_test(encode_frame(0x1, 0x1 ||| 0x4, 2, hb), "HEADERS on even stream 2")
  end

  test "F23: HEADERS on a lower, never-opened stream id is a connection error (h2spec 5.1.1/2)" do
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

    tenant_id = "f23-lower-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", "/"}
    ]

    {:ok, hb, hpack} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)
    # Open stream 3 first, so 1 is below the highest and can never be used.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 3, hb))

    {{:headers, 3, _, _, _}, ps} = recv_content_frame(test_sock, ps)

    {:ok, hb2, _} = H2HpackCodecPair.encode(hpack, headers)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb2))

    {frame, _ps} = drain_to_goaway(test_sock, ps)

    assert {:goaway, _last, 1, _debug} = frame,
           "expected GOAWAY(PROTOCOL_ERROR) for HEADERS on the lower id, got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
  end

  # Stream 3's response DATA may still be arriving when the refusal lands.
  defp drain_to_goaway(sock, ps) do
    case recv_content_frame(sock, ps) do
      {{:goaway, _, _, _} = frame, ps} -> {frame, ps}
      {_other, ps} -> drain_to_goaway(sock, ps)
    end
  end

  # ── F23, half-closed and closed ────────────────────────────────────────
  #
  # RFC 9113 §5.1: once the client has sent END_STREAM its request half is
  # closed, and DATA or HEADERS on it is a STREAM error of type STREAM_CLOSED —
  # EXCEPT that frames the peer already had in flight when WE sent RST_STREAM
  # MUST be ignored. That exception is why every one of these was a silent drop;
  # the bounded `closed_sids` set is what finally tells the two apart.
  defp open_stream_then(upstream_port, first_flags, then_fun) do
    tenant_id = "f23-closed-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    headers = [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", "/"}
    ]

    {:ok, hb, hpack} = H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), headers)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, first_flags, 1, hb))

    then_fun.(test_sock, ps, hpack)
  end

  defp expect_rst(sock, ps, code, label) do
    case recv_content_frame(sock, ps) do
      {{:rst_stream, 1, ^code}, ps} ->
        {:ok, ps}

      {{:rst_stream, 1, other}, _} ->
        flunk("#{label}: expected RST_STREAM code #{code}, got #{other}")

      {_other, ps} ->
        expect_rst(sock, ps, code, label)
    end
  end

  defp with_slow_upstream(fun) do
    {bandit_sup, upstream_port} = start_bandit(SlowPlug)

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    fun.(upstream_port)
  end

  # ── inbound request-body floor on the streams the codec reads itself ─────
  #
  # The bridge translator reads its body under a BodyRateFloor of its own; the
  # direct H2→H2 stream is read by the codec and used to have no per-stream
  # bound at all — one DATA byte per connection idle window held the upstream
  # stream and a StreamBudget slot indefinitely. EchoPlug reads the whole
  # request body, so the upstream never answers on its own and the 408 can
  # only come from the floor. Bridging is disabled so a fallback to the
  # translator (which already had a floor) cannot pass the test for the codec.
  describe "request-body rate floor on the direct H2→H2 stream" do
    defp open_floored_upload(floor_opts) do
      put_bridge_setting(:disabled)
      {bandit_sup, upstream_port} = start_bandit(EchoPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      tenant_id = "body-floor-#{System.unique_integer([:positive])}"
      {test_sock, ps} = start_codec(:http, tenant_id, floor_opts)

      {:ok, hb, _} =
        H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
          {":method", "POST"},
          {":scheme", "http"},
          {":authority", "127.0.0.1:#{upstream_port}"},
          {":path", "/"}
        ])

      # END_HEADERS only: the request body is still to come.
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, hb))
      {test_sock, ps}
    end

    defp expect_408_then_rst(sock, ps) do
      {frame, ps} = recv_content_frame(sock, ps)
      assert {:headers, 1, false, true, block} = frame
      assert response_status(block) == "408"

      {data, ps} = recv_content_frame(sock, ps)
      assert {:data, 1, true, body, _} = data

      # RFC 9113 §8.1: the response stands; the RST(NO_ERROR) stops the upload.
      {:ok, _ps} = expect_rst(sock, ps, 0x0, "408 refusal")
      body
    end

    @tag timeout: 10_000
    test "a client that goes silent mid-upload is refused with 408 + RST_STREAM(NO_ERROR)" do
      {sock, ps} = open_floored_upload(body_floor_idle_ms: 300, body_min_rate_bytes_per_sec: 0)

      assert expect_408_then_rst(sock, ps) =~ "not received in time"
      :gen_tcp.close(sock)
    end

    @tag timeout: 10_000
    test "a byte inside every idle window is refused under the floor" do
      {sock, ps} =
        open_floored_upload(body_floor_idle_ms: 400, body_min_rate_bytes_per_sec: 1_000_000)

      drip =
        spawn(fn ->
          Enum.each(1..40, fn _ ->
            :gen_tcp.send(sock, encode_frame(0x0, 0x0, 1, "a"))
            Process.sleep(250)
          end)
        end)

      assert expect_408_then_rst(sock, ps) =~ "below the minimum rate"
      Process.exit(drip, :kill)
      :gen_tcp.close(sock)
    end

    @tag timeout: 10_000
    test "a client above the floor is left alone" do
      {sock, ps} =
        open_floored_upload(body_floor_idle_ms: 300, body_min_rate_bytes_per_sec: 10)

      # Well above 10 B/s, and END_STREAM retires the floor; the echo comes back.
      Enum.each(1..3, fn _ ->
        :ok = :gen_tcp.send(sock, encode_frame(0x0, 0x0, 1, "chunk"))
        Process.sleep(100)
      end)

      :ok = :gen_tcp.send(sock, encode_frame(0x0, 0x1, 1, "end"))

      {frame, _ps} = recv_content_frame(sock, ps)
      assert {:headers, 1, false, true, block} = frame
      assert response_status(block) == "200"
      :gen_tcp.close(sock)
    end
  end

  test "F23: DATA after the client's END_STREAM is STREAM_CLOSED (h2spec 5.1/5)" do
    with_slow_upstream(fn port ->
      # END_STREAM + END_HEADERS: the request half is finished at the HEADERS.
      open_stream_then(port, 0x1 ||| 0x4, fn sock, ps, _hpack ->
        :ok = :gen_tcp.send(sock, encode_frame(0x0, 0x0, 1, "late"))
        {:ok, _ps} = expect_rst(sock, ps, 0x5, "DATA after END_STREAM")
        :gen_tcp.close(sock)
      end)
    end)
  end

  test "F23: HEADERS after the client's END_STREAM is STREAM_CLOSED (h2spec 5.1/6)" do
    with_slow_upstream(fn port ->
      open_stream_then(port, 0x1 ||| 0x4, fn sock, ps, hpack ->
        {:ok, hb2, _} = H2HpackCodecPair.encode(hpack, [{"x-late", "1"}])
        :ok = :gen_tcp.send(sock, encode_frame(0x1, 0x1 ||| 0x4, 1, hb2))
        {:ok, _ps} = expect_rst(sock, ps, 0x5, "HEADERS after END_STREAM")
        :gen_tcp.close(sock)
      end)
    end)
  end

  test "F23: a zero-increment WINDOW_UPDATE on a stream is PROTOCOL_ERROR (h2spec 6.9/2)" do
    with_slow_upstream(fn port ->
      open_stream_then(port, 0x4, fn sock, ps, _hpack ->
        :ok = :gen_tcp.send(sock, encode_frame(0x8, 0x0, 1, <<0::1, 0::31>>))
        {:ok, _ps} = expect_rst(sock, ps, 0x1, "WINDOW_UPDATE increment 0")
        :gen_tcp.close(sock)
      end)
    end)
  end

  test "F23: a zero-increment WINDOW_UPDATE on an IDLE stream is a CONNECTION error" do
    # §6.9's stream error does not get to run before §5.1 does. This stream was
    # never opened, and on an idle stream §5.1 mandates a connection
    # PROTOCOL_ERROR — RST_STREAM would itself be a violation the peer must
    # treat as a connection error, and it is the opposite of what the forward
    # door's pre-HEADERS peek answers for the same bytes
    # (`Http2Handler.goaway_error_code(:window_update_zero_increment)` = 0x1).
    #
    # This asserted RST_STREAM until 2026-08-24. h2spec `6.9/2` is unaffected:
    # it sends the zero increment on an OPENED stream, which is the test above.
    tenant_id = "f23-wu0-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    :ok = :gen_tcp.send(test_sock, encode_frame(0x8, 0x0, 1, <<0::1, 0::31>>))
    {frame, _ps} = recv_content_frame(test_sock, ps)

    assert {:goaway, _last, 1, _debug} = frame, "got: #{inspect(frame)}"
    :gen_tcp.close(test_sock)
  end

  test "F23: frames on a stream WE reset are still ignored (RFC 9113 §5.1 exception)" do
    # The whole reason every one of these paths was a silent drop. Getting this
    # wrong turns a slow peer's in-flight DATA after our RST into a
    # STREAM_CLOSED storm.
    tenant_id = "f23-we-reset-#{System.unique_integer([:positive])}"
    {test_sock, ps} = start_codec(:http, tenant_id)

    # A request we refuse ourselves: `connection` is malformed (F22), so the
    # codec RSTs stream 1 without ever dialling upstream.
    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:1"},
        {":path", "/"},
        {"connection", "keep-alive"}
      ])

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, hb))
    {{:rst_stream, 1, 1}, ps} = recv_content_frame(test_sock, ps)

    # Body bytes the peer already had in flight. These must draw NOTHING —
    # not a second RST, not a GOAWAY.
    # A PING after them: the codec handles frames in order, so anything it
    # answered the DATA with is on the wire before the PING's ACK.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x1, 1, "in-flight"))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x6, 0x0, 0, "sentinel"))

    answers = frames_before_ping_ack(test_sock, ps, "sentinel", [])

    assert answers == [],
           "a frame on a stream we reset must be ignored, not answered: #{inspect(answers)}"

    :gen_tcp.close(test_sock)
  end

  # The frames the codec sends before its ACK of the PING `payload`, leaving
  # out the SETTINGS and WINDOW_UPDATE frames it may send at any time.
  defp frames_before_ping_ack(sock, ps, payload, acc) do
    case recv_one_frame(sock, ps) do
      {{:ping, true, ^payload}, _ps} -> Enum.reverse(acc)
      {{:settings, _ack, _}, ps} -> frames_before_ping_ack(sock, ps, payload, acc)
      {{:window_update, _sid, _}, ps} -> frames_before_ping_ack(sock, ps, payload, acc)
      {frame, ps} -> frames_before_ping_ack(sock, ps, payload, [frame | acc])
    end
  end
end
