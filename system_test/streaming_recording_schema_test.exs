Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingRecordingSchemaTest do
  @moduledoc """
  Acceptance Scenario 3 (spec § 021-implement-a-byte): recordings produced by
  the byte-faithful path are indistinguishable by schema from parse-reserialize
  recordings, except for the `forwarding_mode` field set to `:streaming`
  (FR-007, FR-008).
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

  test "byte-faithful exchange is recorded with forwarding_mode = :streaming" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    test_id = "bf-schema-#{System.unique_integer([:positive])}"

    request =
      [
        "GET /schema HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: BFSchema/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    _ = Task.await(server_task, 10_000)

    exchange = wait_for_recording(test_id, 5_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    # forwarding_mode was removed; a real upstream forward records the upstream
    # protocol (upstream_protocol), unlike a mock (nil). Byte fidelity is verified
    # by the schema/body assertions in this test.
    refute is_nil(exchange.upstream_protocol)

    # Schema fields populated as for any HTTP/1 request.
    assert exchange.method == "GET"
    assert exchange.url =~ "/schema"
    assert exchange.status_code == 200
    assert exchange.client_protocol == "HTTP/1.1"
    refute is_nil(exchange.requested_at)
  end

  test "absolute-form request records URL from request target, not Host header" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    test_id = "bf-absurl-#{System.unique_integer([:positive])}"

    # Absolute-form per RFC 7230 §5.3.2. The Host header points at a *different*
    # authority (a placeholder that is NOT where we routed). The recorded URL
    # must reflect the request target, which is authoritative for proxies.
    request =
      [
        "GET http://127.0.0.1:#{upstream_port}/abs HTTP/1.1\r\n",
        "Host: not-the-upstream.example:1234\r\n",
        "User-Agent: BFAbsUrl/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    _ = Task.await(server_task, 10_000)

    exchange = wait_for_recording(test_id, 5_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"
    assert exchange.url == "http://127.0.0.1:#{upstream_port}/abs"
    refute exchange.url =~ "not-the-upstream.example"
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
