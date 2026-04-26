Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulMockTest do
  @moduledoc """
  Acceptance Scenario 5 (spec § 021-implement-a-byte): a mock matches an
  incoming HTTP/1.1 request on the byte-faithful path. The proxy returns
  the mock response and never opens an upstream connection (FR-005).

  Status: SKIPPED — mock integration with the byte-faithful path is
  pending. The byte-faithful path queries `RoutingRuleEngine.apply_with_decision`
  for the `{:mock, ...}` decision, but mocks live in the `Tests` resource
  and aren't yet bridged into rule-engine `mock_response` values for this
  path. Un-skip when the bridge is in place.
  """
  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :byte_faithful

  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:4000/api"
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

  @tag :skip
  test "mock match short-circuits without opening upstream", %{api_key: api_key} do
    mock_path = "/bf-mock-#{System.unique_integer([:positive])}"
    mock_body = "I am a mock response, the upstream was never contacted."

    {:ok, mock} =
      create_mock(@tenant_id, %{
        name: "BF mock #{mock_path}",
        conditions: %{
          "url" => %{
            "type" => "url",
            "operator" => "contains",
            "pattern" => mock_path
          }
        },
        status_code: 200,
        response_text_body: mock_body,
        response_headers: %{"content-type" => "text/plain"}
      }, api_key)

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)

    Process.sleep(500)

    # Open a raw TCP listener on a port the request will direct at — but
    # do NOT accept connections. If a connection is observed, the mock did
    # not short-circuit and the test fails.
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
        "User-Agent: BFMock/1.0\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    assert response =~ "200", """
    Expected 200 OK from mock, got:

    #{response}
    """

    assert String.contains?(response, mock_body),
           "Mock response body not present in client response:\n#{response}"

    sentinel_result = Task.await(sentinel_task, 5_000)

    refute_receive :upstream_connected, 100

    assert sentinel_result == :no_connection,
           "Upstream listener observed an inbound connection — mock did not short-circuit"
  end

  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body =
      Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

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
end

ExUnit.run()
