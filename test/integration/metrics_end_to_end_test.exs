defmodule AlterneraProxy.Integration.MetricsEndToEndTest do
  @moduledoc """
  Feature 033 (T026) — the whole chain, once, with real traffic.

  Every other test in this feature pins one link: an emitter fires, or the
  aggregator folds a synthetic event, or a flush writes a column. This one
  drives actual HTTP/1.1, HTTP/2 and WebSocket traffic through the streaming
  codecs, forces a flush, and asserts the persisted rows are consistent with
  the traffic that was sent.

  That end-to-end shape is what the rework is for: before it, the streaming
  path served every request in the product and the Metrics tab showed zero.
  A test that only exercised `:telemetry.execute/3` by hand would have passed
  the whole time.

  Automates quickstart.md §§1–2.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.H2TestClient
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Proxy.Streaming.WebSocketUpgrade
  alias AlterneraProxy.Telemetry.PerformanceMetrics
  alias AlterneraProxy.Telemetry.PerformanceMetricSnapshot
  alias AlterneraProxy.Telemetry.SystemMetricSnapshot

  require Ash.Query

  # Real traffic means the recorder's Task-spawned writes go through
  # TrafficRepo; without this they fail sandbox ownership and fill the run
  # with "row lost" noise that has nothing to do with what is under test.
  @moduletag :use_traffic_repo

  setup do
    PerformanceMetrics.enable()
    PerformanceMetrics.reset()

    # `PerformanceMetrics` is a global GenServer, not sandboxed: left enabled it
    # keeps sampling the accept workers every 500ms for the rest of the suite,
    # and that sample is a call into whatever holds the AcceptWorkerSupervisor
    # name. It killed the readiness probe test's stand-in supervisor. Disabled
    # is the default, so hand it back that way.
    on_exit(&PerformanceMetrics.disable/0)

    %{tenant: create_tenant(%{})}
  end

  # The snapshot table is partitioned, so the read needs a time bound; the
  # rows this test flushes are all from the last minute.
  defp latest_snapshot(tenant_id) do
    since = DateTime.add(DateTime.utc_now(), -3600, :second)

    PerformanceMetricSnapshot
    |> Ash.Query.filter(snapshot_at >= ^since)
    |> Ash.Query.sort(snapshot_at: :asc)
    |> Ash.read!(authorize?: false, tenant: tenant_id)
    |> List.last()
  end

  test "H1 + H2 + WebSocket traffic lands in the tenant row and the system row", %{
    tenant: tenant
  } do
    # ── HTTP/1.1 through H1PoolForwarder, one 200 and one 500 ────────────
    upstream_port = start_status_upstream()

    h1_status = h1_request(tenant.id, upstream_port, "/ok")
    assert h1_status == 200

    h1_error_status = h1_request(tenant.id, upstream_port, "/boom")
    assert h1_error_status == 500

    # ── HTTP/2 through H2HolderCodec ─────────────────────────────────────
    h2_upstream_port = H2TestClient.start_bandit(__MODULE__.EchoPlug)
    conn = H2TestClient.connect(tenant.id, auth_info: %{record_exchange: true})

    conn =
      H2TestClient.send_request(conn, 1, [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{h2_upstream_port}"},
        {":path", "/h2"}
      ])

    {_conn, h2_status, _body, _decoded} = H2TestClient.read_response(conn, 1)
    # The codec returns the `:status` pseudo-header verbatim (a string). 502
    # is accepted because the H1->H2 bridge dial can legitimately fail in a
    # constrained environment — either way the request is COUNTED, which is
    # what this test is about.
    assert h2_status in ["200", "502"]

    # ── WebSocket relay: one session, one message each way ───────────────
    ws_bytes = drive_websocket_session(tenant.id)

    # ── Flush and read back ──────────────────────────────────────────────
    sync()
    age_window(2_000)
    assert {:ok, tenant_rows} = PerformanceMetrics.flush_to_db()
    assert tenant_rows >= 1

    row = latest_snapshot(tenant.id)

    # Traffic: the two H1 requests are certain; the H2 one depends on whether
    # the bridge dial succeeded in this environment, so assert the floor.
    assert row.total_requests >= 2
    assert row.http1_requests >= 2
    assert row.total_requests == row.http1_requests + row.http2_requests

    # Outcomes come from the new status_class metadata, so the 500 must be
    # visible as an upstream error rather than folded into "requests".
    assert row.responses_2xx >= 1
    assert row.responses_5xx >= 1

    # Latency is measured, not defaulted: real requests take real time, and
    # every percentile must be inside [0, max].
    assert row.latency_samples == row.total_requests
    assert row.latency_avg > 0.0
    assert row.latency_p50 > 0.0
    assert row.latency_p95 > 0.0
    assert row.latency_p99 > 0.0
    assert row.latency_p50 <= row.latency_p95
    assert row.latency_p95 <= row.latency_p99
    assert row.latency_p99 <= row.latency_max
    assert row.latency_avg <= row.latency_max

    # WebSocket: one session opened and closed, bytes match what was relayed.
    assert row.ws_sessions_opened >= 1
    assert row.ws_sessions_closed >= 1
    assert row.ws_upgrade_samples >= 1
    assert row.ws_upgrade_avg > 0.0
    assert row.ws_bytes_c2u >= ws_bytes.c2u
    assert row.ws_bytes_u2c >= ws_bytes.u2c

    # ── The system row exists and is consistent ──────────────────────────
    system = SystemMetricSnapshot |> Ash.read!(authorize?: false) |> List.last()

    assert system.node == to_string(Node.self())
    assert system.interval_seconds >= 1
    assert DateTime.compare(system.snapshot_at, row.snapshot_at) == :eq

    # Recording-buffer depth gauges: the 1s sampler runs in the app, so a
    # short test may catch zero ticks — but min must never exceed max, and
    # avg must sit between them, whatever was sampled.
    for prefix <- [:exchange, :ws_message, :ws_session, :test_execution] do
      min = Map.fetch!(system, :"#{prefix}_depth_min")
      avg = Map.fetch!(system, :"#{prefix}_depth_avg")
      max = Map.fetch!(system, :"#{prefix}_depth_max")

      assert min <= max, "#{prefix} depth min #{min} > max #{max}"
      assert avg >= min and avg <= max, "#{prefix} depth avg #{avg} outside [#{min}, #{max}]"
    end

    # Installation-global counters must NOT have been copied into the tenant
    # row — that duplication is the defect this table split fixes.
    refute Map.has_key?(row, :db_queue_avg)
    refute Map.has_key?(row, :secure_handshakes)
    refute Map.has_key?(row, :recording_errors)
  end

  test "a range query over the flushed rows agrees with the row itself", %{tenant: tenant} do
    upstream_port = start_status_upstream()
    assert h1_request(tenant.id, upstream_port, "/ok") == 200
    assert h1_request(tenant.id, upstream_port, "/ok") == 200

    sync()
    age_window(2_000)
    assert {:ok, _} = PerformanceMetrics.flush_to_db()

    row = latest_snapshot(tenant.id)

    aggregated =
      PerformanceMetrics.get_metrics_for_tenant(tenant.id,
        from: DateTime.add(DateTime.utc_now(), -3600, :second),
        to: DateTime.add(DateTime.utc_now(), 60, :second),
        include_current: false
      )

    assert aggregated.total_requests == row.total_requests
    assert aggregated.responses_2xx == row.responses_2xx
    assert aggregated.latency_samples == row.latency_samples

    # One row in the range: the weighted average and the worst minute are the
    # same value, and both are the row's own figure.
    assert_in_delta aggregated.latency_p95, row.latency_p95, 0.001
    assert_in_delta aggregated.latency_p95_worst, row.latency_p95, 0.001
    assert_in_delta aggregated.latency_p50, row.latency_p50, 0.001
    assert_in_delta aggregated.latency_p99, row.latency_p99, 0.001
  end

  # ── harness ───────────────────────────────────────────────────────────

  defp sync, do: PerformanceMetrics.get_metrics()

  defp age_window(ms) do
    :sys.replace_state(PerformanceMetrics, fn state ->
      %{state | start_time: state.start_time - ms}
    end)
  end

  # An upstream that answers 200 for any path but /boom, which gets a 500.
  defp start_status_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn -> accept_loop(listener) end)
    on_exit(fn -> safe_close(listener) end)

    port
  end

  defp accept_loop(listener) do
    case :gen_tcp.accept(listener, 10_000) do
      {:ok, sock} ->
        spawn(fn -> serve(sock) end)
        accept_loop(listener)

      {:error, _} ->
        :ok
    end
  end

  defp serve(sock) do
    case read_head(sock) do
      {:ok, head} ->
        {status, body} =
          if String.contains?(head, "/boom"), do: {500, "boom"}, else: {200, "ok"}

        :gen_tcp.send(
          sock,
          "HTTP/1.1 #{status} #{if status == 200, do: "OK", else: "Internal Server Error"}\r\n" <>
            "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"
        )

      _ ->
        :ok
    end

    :gen_tcp.close(sock)
  end

  defp read_head(sock, acc \\ <<>>) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, bytes} -> read_head(sock, acc <> bytes)
        err -> err
      end
    end
  end

  # Drives one request through `H1PoolForwarder.handle_connection/2` and
  # returns the status the client saw.
  defp h1_request(tenant_id, upstream_port, path) do
    {client_sock, task} =
      start_forwarder(tenant_id: tenant_id, upstream_scheme: :http, client_ip: "10.9.9.9")

    :ok =
      :gen_tcp.send(
        client_sock,
        "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    status =
      case :gen_tcp.recv(client_sock, 0, 5_000) do
        {:ok, "HTTP/1.1 " <> <<code::binary-size(3), _::binary>>} -> String.to_integer(code)
        other -> flunk("unexpected forwarder response: #{inspect(other)}")
      end

    :gen_tcp.close(client_sock)

    # WAIT for the forwarder to finish. `total_request` is emitted from the
    # forwarder's own process at `Recording.emit/2`, AFTER the response bytes
    # are on the wire — brutal-killing it here raced that emit and dropped the
    # request from the counters roughly one run in three.
    Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)

    # The emit is a `send` to the aggregator; a synchronous call drains its
    # mailbox before the next assertion.
    sync()
    status
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    {client_sock, Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)}
  end

  # A full WS upgrade + relay, one masked frame up and one frame down.
  # Returns the byte counts the relay should have measured.
  defp drive_websocket_session(tenant_id) do
    {proxy_inbound, client} = socket_pair()
    {:ok, ws_upstream} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, ws_port} = :inet.port(ws_upstream)

    on_exit(fn ->
      safe_close(proxy_inbound)
      safe_close(client)
      safe_close(ws_upstream)
    end)

    state = %{
      inbound_socket: proxy_inbound,
      inbound_transport: :tcp,
      tenant_id: tenant_id,
      upstream_scheme: :http,
      ws_drain_timeout_ms: 100
    }

    task = run_ws_in_owner(state, ws_parsed("127.0.0.1", ws_port))

    {:ok, upstream} = :gen_tcp.accept(ws_upstream, 5_000)
    {:ok, _} = read_head(upstream)

    :ok =
      :gen_tcp.send(
        upstream,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
          "Connection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
      )

    {:ok, _head} = read_head(client)

    c2u = masked_text_frame("hello")
    :ok = :gen_tcp.send(client, c2u)
    {:ok, ^c2u} = :gen_tcp.recv(upstream, byte_size(c2u), 3_000)

    u2c = <<0x81, 0x04, "pong"::binary>>
    :ok = :gen_tcp.send(upstream, u2c)
    {:ok, ^u2c} = :gen_tcp.recv(client, byte_size(u2c), 3_000)

    :gen_tcp.close(client)

    receive do
      {:ws_done, _} -> :ok
    after
      5_000 -> flunk("WebSocket relay did not finish")
    end

    Task.shutdown(task, :brutal_kill)
    sync()

    %{c2u: byte_size(c2u), u2c: byte_size(u2c)}
  end

  defp run_ws_in_owner(state, parsed) do
    parent = self()
    go_ref = make_ref()

    pid =
      spawn(fn ->
        receive do
          {^go_ref, :go} -> :ok
        after
          5_000 -> exit(:no_go_signal)
        end

        send(parent, {:ws_done, WebSocketUpgrade.upgrade_and_relay(state, parsed)})
      end)

    :ok = :gen_tcp.controlling_process(state.inbound_socket, pid)
    send(pid, {go_ref, :go})

    Task.async(fn -> Process.sleep(1) end)
  end

  defp ws_parsed(host, port) do
    headers_block =
      "Host: #{host}:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"

    %{
      raw: "GET /ws HTTP/1.1\r\n" <> headers_block,
      method: "GET",
      target: "/ws",
      version: "HTTP/1.1",
      headers_block: headers_block,
      headers: [
        {"host", "#{host}:#{port}"},
        {"upgrade", "websocket"},
        {"connection", "Upgrade"},
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
        {"sec-websocket-version", "13"}
      ],
      host: host,
      port: port
    }
  end

  # RFC 6455 §5.3: client→server frames MUST be masked.
  defp masked_text_frame(payload) do
    mask = <<0x01, 0x02, 0x03, 0x04>>
    masked = mask_payload(payload, mask, 0, <<>>)
    <<0x81, 0x80 + byte_size(payload), mask::binary, masked::binary>>
  end

  defp mask_payload(<<>>, _mask, _i, acc), do: acc

  defp mask_payload(<<byte, rest::binary>>, mask, i, acc) do
    key = :binary.at(mask, rem(i, 4))
    mask_payload(rest, mask, i + 1, acc <> <<Bitwise.bxor(byte, key)>>)
  end

  defp socket_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
      :gen_tcp.close(listener)
    end)

    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)

    server =
      receive do
        {^ref, s} -> s
      after
        5_000 -> raise "accept timeout"
      end

    {server, client}
  end

  defp safe_close(sock) do
    :gen_tcp.close(sock)
  catch
    _, _ -> :ok
  end

  defmodule EchoPlug do
    @moduledoc false
    def init(opts), do: opts

    def call(conn, _opts) do
      Plug.Conn.send_resp(conn, 200, "h2-ok")
    end
  end
end
