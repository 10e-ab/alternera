Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingProtocolMismatchFallbackTest do
  @moduledoc """
  T025 — Acceptance Scenario 10 (spec § 023-streaming-proxy, FR-030 / FR-032).

  Given a tenant has streaming proxy enabled but their `allowed_outbound_protocols`
  excludes HTTP/2, when a client attempts an HTTP/2 connection, then the
  connection falls back to parse-and-reserialize for its full lifetime.
  No protocol bridging on the streaming path.

  This test MUST FAIL until:
    * the streaming PathSelector emits `[:reactive_proxy, :path_selector, :decision]`
      with reason `:protocol_mismatch` (FR-030, FR-036)
    * `forwarding_mode: :parse_reserialize` is recorded for protocol-mismatch
      connections on streaming-eligible tenants
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    {:ok, agent} = Agent.start_link(fn -> [] end)

    handler_id = "streaming-protocol-mismatch-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:reactive_proxy, :path_selector, :decision],
      fn event, measurements, metadata, _ ->
        Agent.update(agent, fn acc -> [{event, measurements, metadata} | acc] end)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    %{telemetry_agent: agent}
  end

  setup ctx do
    Agent.update(ctx.telemetry_agent, fn _ -> [] end)
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_allowed_outbound_protocols(tenant, [:http1])
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_allowed_outbound_protocols(tenant, [:http1, :http2])
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  test "client opens H2 with H1-only outbound: connection falls back to parse-reserialize",
       %{telemetry_agent: agent} do
    test_id = "streaming-mismatch-#{System.unique_integer([:positive])}"

    # Open an HTTPS-via-CONNECT-MITM tunnel and advertise ALPN h2 to the proxy's
    # inner TLS. With allowed_outbound_protocols: [:http1] the proxy MUST NOT
    # advertise h2 ALPN to the upstream — but for the test we are asserting
    # path-selector decision regardless of upstream availability. Use a TLS
    # upstream advertising http/1.1 only.
    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    # Open inner TLS with ALPN h2 advertised by the client. Whether ALPN
    # negotiates h2 on the inbound side depends on FR-021; with
    # allowed_outbound_protocols: [:http1] the inbound advertisement should
    # also be http/1.1-only (and the path selector then sees protocol mismatch
    # of intent vs ALPN). For the assertion shape we just need to run a
    # request through and inspect the decision telemetry + recording.

    request =
      [
        "GET /mismatch HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: StreamingMismatch/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    case BF.connect_https_proxy("localhost", upstream_port) do
      {:ok, ssl_sock} ->
        :ok = :ssl.send(ssl_sock, request)
        _response = BF.recv_tls_response(ssl_sock, 5_000)
        :ssl.close(ssl_sock)
        _ = Task.await(server_task, 10_000)

      {:error, reason} ->
        flunk("Could not open CONNECT-MITM tunnel: #{inspect(reason)}")
    end

    # Recording shows :parse_reserialize forwarding for protocol-mismatch.
    exchange = wait_for_recording(test_id, 10_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    assert exchange.forwarding_mode == :parse_reserialize, """
    Expected :parse_reserialize forwarding (protocol mismatch fallback per FR-032),
    got #{inspect(exchange.forwarding_mode)}.
    """

    # Telemetry: PathSelector decision with reason :protocol_mismatch.
    decisions = collect_events(agent)

    assert Enum.any?(decisions, fn {_event, _meas, metadata} ->
             metadata[:decision] == :legacy and metadata[:reason] == :protocol_mismatch
           end),
           "Expected at least one path_selector :decision with reason :protocol_mismatch, " <>
             "got: #{inspect(decisions)}"
  end

  test "subsequent requests on the same connection also use legacy (full-lifetime fallback)" do
    # FR-032: the fallback applies to the connection's full lifetime, not just
    # the first request. Send two sequential requests over the same CONNECT-MITM
    # tunnel and verify both record :parse_reserialize.
    test_id_1 = "streaming-mismatch-life-1-#{System.unique_integer([:positive])}"
    test_id_2 = "streaming-mismatch-life-2-#{System.unique_integer([:positive])}"

    {upstream_port, server_task} = BF.start_tls_keepalive_upstream(2)

    case BF.connect_https_proxy("localhost", upstream_port) do
      {:ok, ssl_sock} ->
        Enum.each([test_id_1, test_id_2], fn tid ->
          request =
            [
              "GET /mismatch-life HTTP/1.1\r\n",
              "Host: localhost:#{upstream_port}\r\n",
              "User-Agent: StreamingMismatchLife/1.0\r\n",
              "X-Test-Request-Id: #{tid}\r\n",
              "\r\n"
            ]
            |> IO.iodata_to_binary()

          :ok = :ssl.send(ssl_sock, request)
          _ = BF.recv_tls_response(ssl_sock, 3_000)
        end)

        :ssl.close(ssl_sock)
        _ = Task.await(server_task, 15_000)

      {:error, reason} ->
        flunk("Could not open CONNECT-MITM tunnel: #{inspect(reason)}")
    end

    Enum.each([test_id_1, test_id_2], fn tid ->
      exchange = wait_for_recording(tid, 10_000)
      assert exchange != nil, "Exchange not recorded for test_id #{tid}"

      assert exchange.forwarding_mode == :parse_reserialize, """
      Expected :parse_reserialize for #{tid} (full-lifetime fallback),
      got #{inspect(exchange.forwarding_mode)}.
      """
    end)
  end

  defp collect_events(agent) do
    Agent.get(agent, & &1) |> Enum.reverse()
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
