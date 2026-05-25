Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.H1PoolInterceptionPortTest do
  @moduledoc """
  Phase G / T100 — port-validation for `H1PoolForwarder` URL/header-only
  mock dispatch.

  Mirrors a slice of `streaming_mock_url_match_test.exs`, but flips the
  Phase-G scaffolding flag `force_streaming_pool_for_interception` on
  the proxy node so dispatch bypasses the `tenant_has_interception?`
  fallback to `ByteFaithfulForward`. The mock match MUST now be served
  by the pool path itself.

  ### Expected lifecycle

  - **Before T101 lands:** RED — the pool path opens upstream (sentinel
    accepts) and returns either upstream bytes or 502; no mock body.
  - **After T101 lands:** GREEN — pool path runs `TestExecutor.execute`
    at HEADERS-received, synthesizes the mock response, never opens
    upstream.
  - **After T106 lands:** the force flag is removed along with
    `tenant_has_interception?/1`; this file should switch to plain
    interception-on tenant setup (or be deleted, since the original
    `streaming_mock_url_match_test.exs` then covers the pool path
    natively).

  Requires distributed Erlang to flip the flag on the running proxy
  node. The proxy must be started with:

      iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server

  (or the equivalent rp024 worktree node — `PROXY_NODE` env overrides).
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()
  @proxy_node System.get_env("PROXY_NODE", "reactive_proxy@127.0.0.1") |> String.to_atom()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    ReactiveProxy.SystemTest.Bootstrap.start_distributed()

    unless Node.alive?() and Node.connect(@proxy_node) do
      raise """
      Test requires distributed Erlang to flip the proxy node's
      `force_streaming_pool_for_interception` flag. Start the proxy with:

        iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
      """
    end

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)
    on_exit(fn -> cleanup_all_tests(@tenant_id, api_key) end)

    # Ensure the pool path is engaged for this tenant (Phase F default
    # leaves it on, but pin explicitly so the test is hermetic).
    original_via_pool =
      :rpc.call(@proxy_node, Application, :get_env, [
        :reactive_proxy,
        :streaming_h1_via_pool,
        :unset
      ])

    :rpc.call(@proxy_node, Application, :put_env, [
      :reactive_proxy,
      :streaming_h1_via_pool,
      true
    ])

    # Phase G scaffolding: force the pool path even when the tenant has
    # active interception (mocks). Without this, `Forwarder.dispatch_h1`
    # routes to `ByteFaithfulForward` and the new pool-resident mock
    # dispatch never runs.
    original_force =
      :rpc.call(@proxy_node, Application, :get_env, [
        :reactive_proxy,
        :force_streaming_pool_for_interception,
        :unset
      ])

    :rpc.call(@proxy_node, Application, :put_env, [
      :reactive_proxy,
      :force_streaming_pool_for_interception,
      true
    ])

    on_exit(fn ->
      restore_env(@proxy_node, :streaming_h1_via_pool, original_via_pool)
      restore_env(@proxy_node, :force_streaming_pool_for_interception, original_force)
    end)

    {:ok, api_key: api_key}
  end

  test "URL mock fires on pool path; no upstream connection opened", %{api_key: api_key} do
    mock_path = "/h1-pool-port-#{System.unique_integer([:positive])}"
    mock_body = "h1 pool port — upstream untouched"
    test_id = "h1-pool-port-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Pool-path URL mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "text/plain"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    # Sentinel listener — accepts MUST NOT happen if pool-path mock
    # dispatch short-circuits before upstream is acquired.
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
        "User-Agent: H1PoolInterceptionPort/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 4_000)
    :gen_tcp.close(sock)

    assert response =~ "200", "Mock did not return 200:\n#{response}"

    assert String.contains?(response, mock_body),
           "Mock body missing — pool path likely forwarded to upstream instead of synthesizing.\nResponse:\n#{response}"

    sentinel_result = Task.await(sentinel_task, 5_000)
    refute_receive :upstream_connected, 100

    assert sentinel_result == :no_connection,
           "Upstream sentinel observed a connection — pool path did not short-circuit on URL mock"
  end

  test "header-only mock fires on pool path", %{api_key: api_key} do
    mock_path = "/h1-pool-hdr-#{System.unique_integer([:positive])}"
    header_value = "phase-g-port-#{System.unique_integer([:positive])}"
    mock_body = "header-matched on pool path"
    test_id = "h1-pool-hdr-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Pool-path header mock #{mock_path}",
          conditions: %{
            "header" => %{
              "type" => "header",
              "field" => "X-Port-Marker",
              "operator" => "equals",
              "value" => header_value
            }
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "text/plain"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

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
        "X-Port-Marker: #{header_value}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 4_000)
    :gen_tcp.close(sock)

    assert response =~ "200", "Header mock did not return 200:\n#{response}"

    assert String.contains?(response, mock_body),
           "Header mock body missing — pool path likely forwarded to upstream.\nResponse:\n#{response}"

    sentinel_result = Task.await(sentinel_task, 5_000)
    refute_receive :upstream_connected, 100
    assert sentinel_result == :no_connection
  end

  test "mock-served exchange records forwarding_mode = :mock on pool path",
       %{api_key: api_key} do
    mock_path = "/h1-pool-mode-#{System.unique_integer([:positive])}"
    test_id = "h1-pool-mode-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Pool-path mode mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
          },
          status_code: 200,
          response_text_body: "ok"
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    request =
      [
        "GET #{mock_path} HTTP/1.1\r\n",
        "Host: example.invalid:80\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 4_000)
    :gen_tcp.close(sock)

    exchange = wait_for_recording(test_id, 5_000)
    assert exchange != nil, "Exchange not recorded for #{test_id}"

    assert exchange.forwarding_mode == :mock,
           "Pool-path mock fire must record forwarding_mode :mock — got #{inspect(exchange.forwarding_mode)}"
  end

  # ------------------------------------------------------------------
  # Helpers (mirror streaming_mock_url_match_test.exs)
  # ------------------------------------------------------------------

  defp restore_env(node, key, :unset) do
    :rpc.call(node, Application, :delete_env, [:reactive_proxy, key])
    :ok
  end

  defp restore_env(node, key, value) do
    :rpc.call(node, Application, :put_env, [:reactive_proxy, key, value])
    :ok
  end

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
