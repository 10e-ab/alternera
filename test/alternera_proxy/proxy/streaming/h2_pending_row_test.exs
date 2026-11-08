defmodule AlterneraProxy.Proxy.Streaming.H2PendingRowTest do
  @moduledoc """
  H2 counterpart to `H1PendingRowTest`.

  `H2HolderCodecTest` already drives this exact path — real Bandit upstream, a
  hand-rolled H2 client, `H2HolderCodec.handle_connection/2` — so
  `Recording.emit_pending/2` runs on every stream those tests forward. But
  nothing there subscribes to StreamBuffer, so `add_message` drops the message
  with no subscribers and the assertion never happens: the calls are executed,
  not verified. This file verifies them.

  The upstream here blocks until the test releases it, so "the row is on the
  monitor while the exchange is still open" is asserted rather than raced. A
  test that only checked the broadcast eventually arrives would still pass with
  the call sitting next to `Recording.emit/2` — which is the bug being fixed.
  """
  # async: false — `setup` stops every holder in the global `H2HolderRegistry`,
  # which would kill the holders of H2 tests running at the same time.
  # It also registers a fixed process name that its upstream plugs send to.
  use ExUnit.Case, async: false

  import Bitwise, only: [|||: 2]

  alias AlterneraProxy.Proxy.Streaming.{
    H2FrameRouter,
    H2HolderCodec,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.StreamTypes

  # The plug hands control back to the test rather than sleeping: a fixed sleep
  # would make "did the row arrive first?" a race with whatever else the box is
  # doing on the serial async:false tail.
  @gate :h2_pending_row_gate

  defmodule HeldPlug do
    @behaviour Plug

    @gate :h2_pending_row_gate

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      send(@gate, {:upstream_has_request, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "released")
    end
  end

  setup do
    # `shared: true`, so the codec process and the Bandit plug can both reach
    # the sandbox — the request path reads settings/pipelines and records the dial.
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

    drain_holder_registry()

    AlterneraProxy.TestHelpers.register_gate!(@gate)
    on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

    :ok
  end

  # A REAL tenant, unlike `H2HolderCodecTest`'s "test-tenant" string: for an
  # unknown tenant the gating and redaction inside `emit_pending/2` take their
  # fallback branches, which is not the shape production runs.
  #
  # The application's StreamBuffer, deliberately not a test instance:
  # `start_test_instance/2` resolves through the caller's process dictionary,
  # and the broadcast under test is made from the codec's own process.
  defp tenant_watching_exchanges(attrs \\ %{}) do
    tenant = AlterneraProxy.TestHelpers.create_tenant(attrs)
    stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))
    StreamBuffer.subscribe([stream], self())
    {tenant, stream}
  end

  test "the row reaches the monitor while the H2 stream is still open" do
    {tenant, stream} = tenant_watching_exchanges()
    {bandit_sup, upstream_port} = start_bandit(HeldPlug)
    on_exit(fn -> stop_bandit(bandit_sup) end)

    {test_sock, codec_pid} = start_codec(tenant.id)
    ps = complete_handshake(test_sock)

    path = "/orders?q=1"

    request_headers = [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", path},
      # Lowercase because HTTP/2 requires it (RFC 7540 §8.1.2) — an uppercase
      # field name here is a stream error at the upstream, not a casing test.
      # Casing preservation is an H1 concern, covered in `H1PendingRowTest`.
      {"accept", "application/json"},
      {"content-length", "0"}
    ]

    {:ok, header_block, _hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), request_headers)

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

    # Upstream has the request and is holding it: no response bytes exist yet,
    # on the wire or in the database.
    assert_receive {:upstream_has_request, upstream_plug}, 5_000

    pending = await_pending(stream)

    assert pending.method == "POST"
    assert pending.url == "http://127.0.0.1:#{upstream_port}#{path}"
    assert pending.query_params == %{"q" => "1"}
    assert pending.client_ip == "127.0.0.1"
    # Stamped by `pending_recording_ctx/1`, not inferred from the accumulator.
    assert pending.client_protocol == "HTTP/2"
    assert pending.direction == :forward
    assert pending.tenant_id == tenant.id
    # Regular headers survive the H2 decode → recording round trip; the
    # `:method`/`:scheme`/`:authority`/`:path` pseudo-headers above are split
    # back out into the row's own fields rather than kept as headers.
    assert pending.request_headers["accept"] == "application/json"
    refute Map.has_key?(pending.request_headers, ":path")
    # Nothing has been read from the client's body yet — the point of
    # broadcasting here rather than at emit time.
    assert pending.request_body_preview == nil

    # Release the upstream and confirm the exchange really does complete: a
    # pending row for a request that never finishes would prove nothing.
    send(upstream_plug, :respond)

    {response, _ps} = recv_content_frame(test_sock, ps)
    assert {:headers, 1, _end_stream?, true, response_block} = response

    {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)
    assert {":status", "200"} = List.keyfind(decoded, ":status", 0)

    # Same id ⇒ the LiveView stream replaces the pending row in place. If these
    # ever diverge the monitor grows a duplicate whose top half never completes.
    exchange = await_exchange(stream)
    assert exchange.id == pending.id
    assert exchange.status_code == 200
    assert exchange.url == pending.url

    # Pins which call site this covers: an HTTP/2 upstream means the request
    # went out through the holder arm, not the H1 bridge.
    assert exchange.upstream_protocol == "HTTP/2"

    :gen_tcp.close(test_sock)
    down = Process.monitor(codec_pid)
    assert_receive {:codec_done, {:ok, summary}}, 5_000
    assert summary.streams_total == 1

    # The codec sends `:codec_done` from inside the process, so it is still
    # alive for a moment afterwards: wait for the exit rather than reading
    # `Process.alive?/1` in the gap (it read `true` on a loaded machine).
    assert_receive {:DOWN, ^down, :process, ^codec_pid, _reason}, 5_000
  end

  test "the H1-bridged arm broadcasts its pending row too" do
    # Constraining outbound to HTTP/1.1 makes `h2_outbound_disallowed?/1` true,
    # so the codec auto-engages the H2→H1 translator instead of the holder.
    # That is a second, separate `emit_pending/2` call site; without its own
    # test, a tenant with no H2 outbound would silently keep the old
    # response-only behavior.
    {tenant, stream} =
      tenant_watching_exchanges(%{allowed_outbound_protocols: [:http1, :https1]})

    {bandit_sup, upstream_port} = start_bandit(HeldPlug)
    on_exit(fn -> stop_bandit(bandit_sup) end)

    {test_sock, _codec_pid} = start_codec(tenant.id)
    ps = complete_handshake(test_sock)

    request_headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:#{upstream_port}"},
      {":path", "/bridged"}
    ]

    {:ok, header_block, _hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), request_headers)

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

    assert_receive {:upstream_has_request, upstream_plug}, 5_000

    pending = await_pending(stream)
    assert pending.method == "GET"
    assert pending.url == "http://127.0.0.1:#{upstream_port}/bridged"
    # The client still spoke HTTP/2 to us; only the upstream leg is H1.
    assert pending.client_protocol == "HTTP/2"

    send(upstream_plug, :respond)

    {response, _ps} = recv_content_frame(test_sock, ps)
    assert {:headers, 1, _end_stream?, true, response_block} = response

    {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)
    assert {":status", "200"} = List.keyfind(decoded, ":status", 0)

    exchange = await_exchange(stream)
    assert exchange.id == pending.id
    # Confirms the bridge really was the path taken, not the holder.
    assert exchange.upstream_protocol == "HTTP/1.1"

    :gen_tcp.close(test_sock)
    assert_receive {:codec_done, {:ok, _summary}}, 5_000
  end

  ## ── harness ───────────────────────────────────────────────────────────
  #
  # Same shape as `H2HolderCodecTest`'s helpers. Duplicated rather than shared:
  # extracting them would mean touching a passing 16-test file to add a test.

  defp drain_holder_registry do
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
  end

  defp start_bandit(plug) do
    {:ok, pid} =
      Bandit.start_link(
        plug: plug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    listener_pid =
      pid
      |> Supervisor.which_children()
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {_, port} = ThousandIsland.Listener.listener_info(listener_pid)
    {pid, port}
  end

  defp stop_bandit(pid) do
    if Process.alive?(pid) do
      try do
        Supervisor.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end
  end

  defp start_codec(tenant_id) do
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

            send(parent, {:codec_done, result})
        end
      end)

    # Ownership must transfer before the codec sets the socket active, or the
    # first inbound frames land in the test process's mailbox.
    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)
    Process.flag(:trap_exit, true)

    {test_sock, codec_pid}
  end

  # Server SETTINGS + connection WINDOW_UPDATE, our SETTINGS, both ACKs.
  defp complete_handshake(test_sock) do
    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)

    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))

    {{:settings, true, []}, ps} = recv_one_frame(test_sock, ps)
    ps
  end

  defp await_pending(stream) do
    assert_receive {:stream_batch, ^stream, batch}, 5_000

    case Enum.find_value(batch.messages, fn
           {:new_request, req} -> req
           _ -> nil
         end) do
      nil -> await_pending(stream)
      req -> req
    end
  end

  # The completed exchange is broadcast by `ExchangeBuffer` after the async DB
  # commit, so it lands in a later batch than the pending row — which is the
  # whole point of the feature.
  defp await_exchange(stream) do
    assert_receive {:stream_batch, ^stream, batch}, 5_000

    case Enum.find_value(batch.messages, fn
           {:new_exchange, ex} -> ex
           _ -> nil
         end) do
      nil -> await_exchange(stream)
      ex -> ex
    end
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

  defp recv_one_frame(_sock, %{pending: [frame | rest]} = ps), do: {frame, %{ps | pending: rest}}

  defp recv_one_frame(sock, %{pending: []} = ps) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, [f | rest], router} -> {f, %{ps | router: router, pending: rest}}
          {:ok, [], router} -> recv_one_frame(sock, %{ps | router: router})
          err -> raise "frame parse failed: #{inspect(err)}"
        end

      err ->
        raise "frame recv failed: #{inspect(err)}"
    end
  end

  # Skip connection-management frames a compliant peer may interleave at any
  # time — the codec re-advertises MAX_CONCURRENT_STREAMS whenever the shared
  # StreamBudget changes, which happens under full-suite load.
  defp recv_content_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, _ack, _}, ps} -> recv_content_frame(sock, ps)
      {{:window_update, _sid, _}, ps} -> recv_content_frame(sock, ps)
      {{:ping, _ack, _}, ps} -> recv_content_frame(sock, ps)
      other -> other
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end
end
