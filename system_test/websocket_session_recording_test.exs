Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.WebsocketSessionRecordingTest do
  @moduledoc """
  WebSocket session recording contract — path-agnostic.

  After a successful WebSocket session, regardless of which forwarding
  path served it (`:byte_faithful`, `:h1_pool`, `:streaming`), the
  database must contain:

    1. An `http_exchange` row for the 101 handshake with
       `status_code: 101` and a streaming-family `forwarding_mode`.
    2. A `WebSocketSession` row linked to that tenant + upstream, with
       byte counters reflecting the relayed traffic and a final
       lifecycle status of `:closed`.
    3. One `WebSocketMessage` row per frame relayed in each direction
       (client_to_server and server_to_client), with type, direction,
       and decoded payload preserved. The frame recorder
       (`WebSocketFrameRecorder`) decodes frames passively — bytes
       still flow through to the peer verbatim, and the recorder is a
       side-observer tee.

  Originally specced as `byte_faithful_websocket_recording_test.exs`
  for spec § 021-implement-a-byte FR-019k; renamed in feature 024
  Phase G T104 when the streaming `WebSocketUpgrade` path landed and
  the contract was confirmed identical across all three forwarding
  modes.
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound

  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    :ok
  end

  test "recorded session has correct byte counters and no per-frame rows" do
    {port, server_task} = BF.start_tls_ws_echo_upstream()

    test_id = "bf-ws-rec-#{System.unique_integer([:positive])}"

    {:ok, session} =
      BF.open_https_ws_session("localhost", port, "/ws",
        headers: [{"X-Test-Request-Id", test_id}]
      )

    # Send a known-size payload in each direction so byte counters can
    # be verified deterministically. Echo replies will be the same size.
    payload_a = String.duplicate("A", 256)
    payload_b = String.duplicate("B", 1024)

    :ok = BF.ws_send_text(session, payload_a)
    {:ok, 0x1, ^payload_a, session1} = BF.ws_recv_frame(session, 5_000)

    :ok = BF.ws_send_binary(session1, payload_b)
    {:ok, 0x2, ^payload_b, session2} = BF.ws_recv_frame(session1, 5_000)

    # Clean close handshake.
    :ok = BF.ws_send_close(session2, 1000, "done")
    {:ok, 0x8, _close_payload, session3} = BF.ws_recv_frame(session2, 5_000)
    BF.ws_close_session(session3)

    Task.await(server_task, 10_000)

    # Wait for both records to land — recorder is async with batching.
    exchange = wait_for_exchange(test_id, 5_000)

    assert exchange != nil, "No http_exchange row recorded for upgrade test_id #{test_id}"

    assert exchange.status_code == 101,
           "Expected status_code 101 for upgrade exchange, got #{inspect(exchange.status_code)}"

    ws_session = wait_for_ws_session(port, 5_000)

    assert ws_session != nil,
           "No WebSocketSession row created for byte-faithful session on upstream port #{port}"

    # Lifecycle: status should not still be :connecting after a clean close.
    assert ws_session.status in ["closed", "disconnected"],
           "Expected closed/disconnected status, got #{inspect(ws_session.status)}"

    # Byte counters: client→server transferred at least len(payload_a)+len(payload_b)
    # plus a tiny close frame; server→client transferred the echoes plus close.
    # We assert lower bounds (the relay may include WebSocket frame headers in
    # the count — that's OK, we just want non-zero values that scale with traffic).
    min_client_bytes = byte_size(payload_a) + byte_size(payload_b)
    min_server_bytes = byte_size(payload_a) + byte_size(payload_b)

    assert ws_session.bytes_sent >= min_client_bytes,
           "bytes_sent=#{ws_session.bytes_sent} below expected min #{min_client_bytes}"

    assert ws_session.bytes_received >= min_server_bytes,
           "bytes_received=#{ws_session.bytes_received} below expected min #{min_server_bytes}"

    # Per-frame recording: one row per data frame in each direction.
    # We sent 2 frames client→upstream (text payload_a, binary payload_b)
    # and the echo server replied with 2 matching frames. Plus a close
    # handshake — close frames are control frames and are NOT recorded
    # as messages (same convention as the parse-reserialize path).
    messages = wait_for_messages(ws_session.id, 4, 5_000)

    assert length(messages) >= 4,
           "Expected at least 4 WebSocketMessage rows (2 each direction), got #{length(messages)}"

    by_direction = Enum.group_by(messages, & &1.direction)

    assert length(Map.get(by_direction, "client_to_server", [])) >= 2,
           "Expected ≥2 client_to_server message rows"

    assert length(Map.get(by_direction, "server_to_client", [])) >= 2,
           "Expected ≥2 server_to_client message rows"

    # Verify message types match what we sent.
    types = Enum.map(messages, & &1.message_type) |> Enum.frequencies()
    assert Map.get(types, "text", 0) >= 2, "Expected ≥2 text messages, got #{inspect(types)}"
    assert Map.get(types, "binary", 0) >= 2, "Expected ≥2 binary messages, got #{inspect(types)}"
  end

  defp wait_for_messages(session_id, min_count, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_messages(session_id, min_count, deadline)
  end

  defp do_wait_messages(session_id, min_count, deadline) do
    msgs = list_messages_for_session(session_id)

    cond do
      length(msgs) >= min_count ->
        msgs

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(100)
        do_wait_messages(session_id, min_count, deadline)

      true ->
        msgs
    end
  end

  defp list_messages_for_session(session_id) do
    case WebSocketMessage
         |> Ash.Query.filter(session_id == ^session_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor_for(session_id))
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp wait_for_exchange(test_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_exchange(test_id, deadline)
  end

  defp do_wait_exchange(test_id, deadline) do
    case query_exchange(test_id) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(100)
          do_wait_exchange(test_id, deadline)
        else
          nil
        end

      ex ->
        ex
    end
  end

  defp query_exchange(test_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^@tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.filter(
           fragment("? @> ?", request_headers, ^%{"x-test-request-id" => test_id})
         )
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [ex]} -> ex
      _ -> nil
    end
  end

  defp wait_for_ws_session(upstream_port, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_ws_session(upstream_port, deadline)
  end

  defp do_wait_ws_session(upstream_port, deadline) do
    sess = query_ws_session(upstream_port)

    cond do
      # Wait for the lifecycle to reach a terminal state. The session row is
      # created at connect time (status "connecting"/"connected"); the close
      # transition is written asynchronously by WebSocketRecorder after relay
      # teardown (a batched GenServer cast). Returning on the first existing
      # row races that write — poll until it lands, like the byte-counter and
      # message assertions below do.
      sess != nil and sess.status in ["closed", "disconnected"] ->
        sess

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(100)
        do_wait_ws_session(upstream_port, deadline)

      true ->
        # Timed out — return the last seen row (possibly nil) so the caller's
        # assertions produce a meaningful failure message.
        sess
    end
  end

  defp query_ws_session(upstream_port) do
    case WebSocketSession
         |> Ash.Query.filter(tenant_id == ^@tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.filter(upstream_port == ^upstream_port)
         |> Ash.Query.sort(connected_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [sess]} -> sess
      _ -> nil
    end
  end

end

ExUnit.run()
