defmodule ReactiveProxy.Proxy.Streaming.H2HolderCodecTest do
  # End-to-end test for the streaming H2 codec wired to the holder.
  # Real Bandit H2 upstream + a hand-rolled H2 client on a loopback
  # socket pair drives the codec.
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.{
    H2ConnectionHolder,
    H2FrameRouter,
    H2HolderCodec,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  import Bitwise, only: [|||: 2]

  # Drain the registry between tests.
  setup do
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
      |> Plug.Conn.send_resp(200, "hello from upstream")
    end
  end

  defp start_bandit do
    {:ok, pid} =
      Bandit.start_link(
        plug: HelloPlug,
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
      spawn_link(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: "test-tenant",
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
    {response_headers, ps} = recv_one_frame(test_sock, ps)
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

  test "stale-connection reaper (Process.exit :timeout) is handled as a clean reap, not a fault" do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      spawn_link(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: "reaper-tenant",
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

  defp drain_body(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload} -> acc <> payload
      {:data, ^sid, false, payload} -> drain_body(sock, ps, sid, acc <> payload)
      _other -> drain_body(sock, ps, sid, acc)
    end
  end

  # Run a single H2 client through a fresh codec connected to the
  # given upstream port. Returns once the response body is read.
  defp run_one_client(upstream_port, tenant_id) do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      spawn_link(fn ->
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

    {{:headers, 1, _, true, _block}, ps} = recv_one_frame(test_sock, ps)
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
    body1 = run_one_client(upstream_port, "shared-tenant")
    assert body1 == "hello from upstream"

    # Snapshot the registry — exactly one holder for the upstream key.
    key = {"shared-tenant", "127.0.0.1", upstream_port, :http}
    holders_after_first = Registry.lookup(H2HolderRegistry, key)
    assert length(holders_after_first) == 1
    [{holder_pid_1, _}] = holders_after_first

    # Second client to the same upstream: codec is brand new, but
    # acquire/5 should find the existing holder and reuse it.
    body2 = run_one_client(upstream_port, "shared-tenant")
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
      case ReactiveProxy.Proxy.StreamBudget.claim_stream(tenant_id) do
        :ok -> loop.(loop, n + 1)
        {:error, :budget_exhausted} -> n
      end
    end

    claimed_count = saturate_loop.(saturate_loop, 0)
    assert claimed_count > 0, "could not claim any budget — test setup wrong"

    on_exit(fn ->
      # Release everything we claimed so the budget recovers for other tests.
      Enum.each(1..claimed_count, fn _ ->
        ReactiveProxy.Proxy.StreamBudget.release_stream(tenant_id)
      end)
    end)

    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      spawn_link(fn ->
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

    {frame, _ps} = recv_one_frame(test_sock, ps)

    assert {:rst_stream, 1, 7} = frame,
           "expected RST_STREAM(REFUSED_STREAM), got: #{inspect(frame)}"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 3_000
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
      Registry.lookup(H2HolderRegistry, {"tenant-A", "127.0.0.1", upstream_port, :http})

    [{holder_b, _}] =
      Registry.lookup(H2HolderRegistry, {"tenant-B", "127.0.0.1", upstream_port, :http})

    assert holder_a != holder_b
  end
end
