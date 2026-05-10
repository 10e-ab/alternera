Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingConnectionRecordingTest do
  @moduledoc """
  T029 — Connection-level recording on the streaming path
  (spec § 023-streaming-proxy, FR-033a / FR-033b).

  Each client connection accepted by the streaming path produces one
  `inbound_connections` row capturing transport, TLS metadata, source
  IP/port, tenant, lifecycle timestamps, and HTTP protocol version.
  Each upstream connection opened produces one `outbound_connections`
  row. Each `http_exchange` row links to its `inbound_connection_id`
  and (when applicable) `outbound_connection_id`.

  For HTTP/2 streaming, ONE pooled `outbound_connections` row may carry
  multiple stream-pair exchanges. Multiple inbound connections multiplexing
  onto the same pooled upstream link to the same `outbound_connection_id`.

  This test MUST FAIL until the streaming path's recorder produces the
  full connection-level recording.
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.InboundConnection
  alias ReactiveProxy.Proxy.OutboundConnection
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  test "HTTP/1.1 plain TCP: inbound + outbound rows linked to http_exchange" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    test_id = "streaming-conn-tcp-#{System.unique_integer([:positive])}"

    request =
      [
        "GET /conn-recording HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingConnRec/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)
    _ = Task.await(server_task, 10_000)

    exchange = wait_for_recording(test_id, 10_000)
    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    assert exchange.forwarding_mode in [:streaming, :h1_pool], """
    Expected streaming-family forwarding_mode (:streaming or :h1_pool)
    for plain HTTP/1.1, got #{inspect(exchange.forwarding_mode)}
    """

    refute is_nil(exchange.inbound_connection_id),
           "http_exchange.inbound_connection_id MUST be set on streaming path (FR-033a)"

    refute is_nil(exchange.outbound_connection_id),
           "http_exchange.outbound_connection_id MUST be set on streaming path (FR-033a)"

    inbound = fetch_inbound(exchange.inbound_connection_id)
    outbound = fetch_outbound(exchange.outbound_connection_id)

    assert inbound != nil, "inbound_connections row missing"
    assert outbound != nil, "outbound_connections row missing"

    assert inbound_transport(inbound) in [:tcp, "tcp"],
           "Expected inbound transport :tcp, got #{inspect(inbound_transport(inbound))}"

    refute is_nil(get(inbound, :client_ip)) and is_nil(get(inbound, "client_ip")),
           "inbound_connections.client_ip must be populated"

    assert get(inbound, :tenant_id) == @tenant_id or get(inbound, "tenant_id") == @tenant_id
  end

  test "HTTP/1.1 over TLS via CONNECT-MITM: inbound row records TLS metadata" do
    test_id = "streaming-conn-tls-#{System.unique_integer([:positive])}"
    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    request =
      [
        "GET /conn-tls HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: StreamingConnTls/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    case BF.connect_https_proxy("localhost", upstream_port) do
      {:ok, ssl_sock} ->
        :ok = :ssl.send(ssl_sock, request)
        _ = BF.recv_tls_response(ssl_sock, 5_000)
        :ssl.close(ssl_sock)
        _ = Task.await(server_task, 10_000)

      {:error, reason} ->
        flunk("CONNECT-MITM tunnel failed: #{inspect(reason)}")
    end

    exchange = wait_for_recording(test_id, 10_000)
    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    refute is_nil(exchange.inbound_connection_id)
    inbound = fetch_inbound(exchange.inbound_connection_id)
    assert inbound != nil, "inbound_connections row missing"

    # TLS metadata: at least one of the standard fields present.
    tls_keys = [
      :tls_version,
      :tls_cipher,
      :alpn_protocol,
      :sni,
      "tls_version",
      "tls_cipher",
      "alpn_protocol",
      "sni"
    ]

    populated =
      Enum.filter(tls_keys, fn k ->
        v = get(inbound, k)
        not is_nil(v) and v != ""
      end)

    assert populated != [], """
    inbound_connections row for TLS connection must have TLS metadata populated.
    Inspected fields: #{inspect(tls_keys)}
    Got: #{inspect(Map.from_struct(inbound))}
    """
  end

  test "HTTP/2 multiplexed: ONE outbound row, multiple http_exchange rows linked to it" do
    # FR-033b: pooled H2 upstream connection produces a single
    # outbound_connections row that all stream-pair exchanges link to.

    # TODO(T044/T046): set up a synthetic h2 upstream (cleartext h2c or
    # ALPN-h2 inside CONNECT-MITM) that accepts multiple multiplexed streams.
    # For now flunk with the assertion shape spelled out so the implementer
    # knows what to drive.

    flunk(
      "Awaiting T032-T036/T041 (streaming H2 codec). Test should: " <>
        "open one H2 connection through the proxy, send 5 multiplexed streams " <>
        "to the same upstream authority, then assert exactly ONE " <>
        "outbound_connections row was created for those exchanges and ALL " <>
        "five http_exchange rows have the same outbound_connection_id."
    )
  end

  test "multiple inbound connections sharing pooled outbound: same outbound_connection_id" do
    # FR-033b second clause: multiple client connections multiplexing onto
    # the same pooled upstream connection produce multiple inbound_connections
    # rows linking to the same outbound_connection_id. Pooling per FR-017
    # is keyed by (tenant_id, host, port).

    test_id_1 = "streaming-conn-pool-1-#{System.unique_integer([:positive])}"
    test_id_2 = "streaming-conn-pool-2-#{System.unique_integer([:positive])}"

    {upstream_port, server_task} = BF.start_keepalive_upstream(2)

    # Two SEPARATE inbound connections to the same upstream host:port. They
    # should pool onto the same outbound when the first request returns the
    # connection to the pool before the second is dispatched.
    Enum.each([test_id_1, test_id_2], fn tid ->
      request =
        [
          "GET /pool HTTP/1.1\r\n",
          "Host: 127.0.0.1:#{upstream_port}\r\n",
          "User-Agent: StreamingPool/1.0\r\n",
          "X-Test-Request-Id: #{tid}\r\n",
          "Connection: close\r\n",
          "\r\n"
        ]
        |> IO.iodata_to_binary()

      {:ok, sock} = BF.connect_proxy()
      :ok = :gen_tcp.send(sock, request)
      _ = BF.recv_response(sock, 5_000)
      :gen_tcp.close(sock)
    end)

    _ = Task.await(server_task, 15_000)

    ex1 = wait_for_recording(test_id_1, 10_000)
    ex2 = wait_for_recording(test_id_2, 10_000)

    assert ex1 != nil and ex2 != nil, "Both exchanges must be recorded"

    # Two distinct inbound_connections (separate client TCP sockets).
    assert ex1.inbound_connection_id != ex2.inbound_connection_id, """
    Expected separate inbound_connections rows for two separate client connections,
    got the same id: #{inspect(ex1.inbound_connection_id)}
    """

    # Same pooled outbound_connections id (FR-017 + FR-033b).
    assert ex1.outbound_connection_id == ex2.outbound_connection_id, """
    Expected the same pooled outbound_connection_id when two inbound connections
    target the same (tenant, host, port). Got #{inspect(ex1.outbound_connection_id)}
    and #{inspect(ex2.outbound_connection_id)}.
    """
  end

  defp inbound_transport(record) do
    # The InboundConnection schema field is `:connection_type`
    # (`:http` for plaintext TCP, `:https` for TLS) — there is no
    # `:transport` field. Map back to the `:tcp`/`:tls` vocabulary the
    # acceptance scenario uses.
    case get(record, :connection_type) || get(record, "connection_type") do
      :http -> :tcp
      :https -> :tls
      "http" -> :tcp
      "https" -> :tls
      other -> other
    end
  end

  defp get(record, key) when is_struct(record) do
    Map.get(Map.from_struct(record), key)
  end

  defp get(record, key) when is_map(record), do: Map.get(record, key)
  defp get(_, _), do: nil

  defp fetch_inbound(id) do
    case InboundConnection
         |> Ash.Query.filter(id == ^id)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [row]} -> row
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp fetch_outbound(id) do
    case OutboundConnection
         |> Ash.Query.filter(id == ^id)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [row]} -> row
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp wait_for_recording(test_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(test_id, deadline)
  end

  defp do_wait(test_id, deadline) do
    case query_by_test_id(test_id) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(100)
          do_wait(test_id, deadline)
        else
          nil
        end

      ex ->
        ex
    end
  end

  defp query_by_test_id(test_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^@tenant_id)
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
end

ExUnit.run()
