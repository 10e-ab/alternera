Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingMockUrlMatchTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 6 (T019).

  A mock with a URL matcher fires on the streaming path:
    - the proxy returns the mock response to the client
    - **no upstream connection is opened** for that request
    - other concurrent or subsequent requests on the same client
      connection that don't match continue to flow through the
      streaming path normally
    - the recorded exchange has `forwarding_mode: :mock`

  EXPECTED STATE: RED until T043 (Forwarder) wires `TestExecutor.execute`
  on the streaming path before forwarding, and T046 marks mock-served
  exchanges with `forwarding_mode: :mock` (per FR-034).
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)
    on_exit(fn -> cleanup_all_tests(@tenant_id, api_key) end)
    {:ok, api_key: api_key}
  end

  test "mock URL match fires; no upstream connection opened", %{api_key: api_key} do
    mock_path = "/streaming-mock-#{System.unique_integer([:positive])}"
    mock_body = "streaming mock — upstream untouched"
    test_id = "streaming-mock-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(@tenant_id, %{
        name: "Streaming mock #{mock_path}",
        conditions: %{
          "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
        },
        status_code: 200,
        response_text_body: mock_body,
        response_headers: %{"content-type" => "text/plain"}
      }, api_key)

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    # Sentinel listener — listens but never accepts. If the streaming path
    # opens an upstream connection, accept will succeed and the test fails.
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, sentinel_port} = :inet.port(listen)
    parent = self()

    sentinel_task =
      Task.async(fn ->
        case :gen_tcp.accept(listen, 3_000) do
          {:ok, sock} ->
            send(parent, :upstream_connected)
            :gen_tcp.close(sock)
            :gen_tcp.close(listen)
            :connected

          {:error, :timeout} ->
            :gen_tcp.close(listen)
            :no_connection
        end
      end)

    request =
      [
        "GET #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{sentinel_port}\r\n",
        "User-Agent: StreamingMock/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    assert response =~ "200", "Mock did not return 200:\n#{response}"
    assert String.contains?(response, mock_body), "Mock body missing in response:\n#{response}"

    sentinel_result = Task.await(sentinel_task, 5_000)
    refute_receive :upstream_connected, 100

    assert sentinel_result == :no_connection,
           "Upstream sentinel observed a connection — mock did not short-circuit on streaming path"
  end

  test "non-matching request on same client connection forwards normally", %{api_key: api_key} do
    mock_path = "/sm-mock-only-#{System.unique_integer([:positive])}"
    other_path = "/sm-passthrough-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(@tenant_id, %{
        name: "Mock that only fires on #{mock_path}",
        conditions: %{
          "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
        },
        status_code: 200,
        response_text_body: "MOCKED",
        response_headers: %{"content-type" => "text/plain"}
      }, api_key)

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    # Real upstream serving the non-matching request.
    {upstream_port, server_task} = BF.start_keepalive_upstream(1)

    {:ok, sock} = BF.connect_proxy()

    # First: send the non-matching request to the real upstream. Must
    # forward; mock must not fire.
    req1 =
      [
        "GET #{other_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    :ok = :gen_tcp.send(sock, req1)
    response1 = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    upstream_received = Task.await(server_task, 10_000)

    refute response1 =~ "MOCKED",
           "Mock fired for non-matching request: #{response1}"

    assert is_list(upstream_received) and length(upstream_received) == 1,
           "Upstream did not see the passthrough request: #{inspect(upstream_received)}"

    assert String.contains?(hd(upstream_received), other_path),
           "Passthrough request body missing target path"
  end

  test "mock-served exchange records forwarding_mode = :mock", %{api_key: api_key} do
    mock_path = "/sm-mode-#{System.unique_integer([:positive])}"
    test_id = "sm-mode-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(@tenant_id, %{
        name: "Mode-recording mock #{mock_path}",
        conditions: %{
          "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
        },
        status_code: 200,
        response_text_body: "ok"
      }, api_key)

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    request =
      [
        "GET #{mock_path} HTTP/1.1\r\n",
        "Host: example.invalid:80\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    exchange = wait_for_recording(test_id, 5_000)
    assert exchange != nil, "Exchange not recorded for #{test_id}"

    # forwarding_mode was removed; the reliable mock signal is the recorded test
    # execution (executed_test_id / test_executed), not the protocol — a mock and
    # a real H1→H1 forward both record upstream_protocol "HTTP/1.1".
    assert exchange.test_executed == true and exchange.executed_test_id == mock.id,
           "Mock fire must record the executed mock test — got test_executed=" <>
             "#{inspect(exchange.test_executed)} executed_test_id=#{inspect(exchange.executed_test_id)}"
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body = Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => tests}}} ->
        Enum.each(tests, fn %{"id" => id} -> delete_test(tenant_id, id, api_key) end)

      _ ->
        :ok
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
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
         |> Ash.Query.load([:pipelines_applied, :test_executed, :user_agent])
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [ex]} -> ex
      _ -> nil
    end
  end
end

ExUnit.run()
