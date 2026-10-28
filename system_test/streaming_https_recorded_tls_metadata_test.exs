Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingHttpsRecordedTlsMetadataTest do
  @moduledoc """
  T059 verification: byte-faithful exchanges over HTTPS must record the
  upstream-side TLS metadata (`alpn_protocol`, `protocol_negotiated`)
  in the same fields the parse-reserialize path uses on `http_exchanges`.

  Before T059, byte-faithful built a plain map for the response wrapper,
  which fell through to the recorder's nil-defaults clause — every HTTPS
  byte-faithful exchange recorded `alpn_protocol: nil`.

  This test makes a single HTTPS byte-faithful request through a
  CONNECT-MITM tunnel to a TLS upstream that advertises ALPN `http/1.1`,
  then queries the recorded exchange and asserts the metadata is set.
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.Proxy.HttpExchange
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

    %{tenant: tenant}
  end

  test "HTTPS byte-faithful exchange records alpn_protocol and protocol_negotiated" do
    test_id = "bf-https-tls-meta-#{System.unique_integer([:positive])}"
    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    request =
      [
        "GET /tls-meta HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: BFHttpsTlsMeta/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", upstream_port)
    :ok = :ssl.send(ssl_sock, request)
    response = BF.recv_tls_response(ssl_sock, 5_000)
    :ssl.close(ssl_sock)

    _ = Task.await(server_task, 10_000)

    assert response =~ "200", "Expected 200 from TLS upstream, got:\n#{response}"

    exchange = wait_for_recording(test_id, 5_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    # forwarding_mode removed; a real upstream forward (not a mock) records the
    # upstream protocol. TLS metadata / byte fidelity verified below.
    refute is_nil(exchange.upstream_protocol)

    assert exchange.alpn_protocol == "http/1.1",
           "Expected alpn_protocol \"http/1.1\" on byte-faithful HTTPS exchange, got #{inspect(exchange.alpn_protocol)}"

    assert exchange.protocol_negotiated == true,
           "Expected protocol_negotiated true on byte-faithful HTTPS exchange, got #{inspect(exchange.protocol_negotiated)}"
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
end

ExUnit.run()
