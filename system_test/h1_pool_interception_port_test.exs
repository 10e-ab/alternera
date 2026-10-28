Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.H1PoolInterceptionPortTest do
  @moduledoc """
  Phase G / T100–T101 — port-validation for `H1PoolForwarder` URL/header-only
  mock dispatch.

  Mirrors a slice of `streaming_mock_url_match_test.exs`. Post-T107 the H1
  pool path serves URL/header mock dispatch inline (`TestExecutor.execute`
  at HEADERS-received, synthesizing the mock and never opening upstream) —
  `H1PoolForwarder` is the sole H1 forward path so the mock MUST be served
  by it.

  Requires distributed Erlang to attach to the proxy node for the cleanup
  RPCs. The proxy must be started with:

      iex --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server

  (or the equivalent rp024 worktree node — `PROXY_NODE` env overrides).
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.Bootstrap
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()
  @proxy_node System.get_env("PROXY_NODE", "alternera_proxy@127.0.0.1") |> String.to_atom()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    Bootstrap.start_distributed()

    unless Node.alive?() and Node.connect(@proxy_node) do
      raise """
      Test requires distributed Erlang to attach to the proxy node. Start
      the proxy with:

        iex --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server
      """
    end

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)
    on_exit(fn -> cleanup_all_tests(@tenant_id, api_key) end)

    # T107: the H1 pool path is the sole H1 forward path and serves
    # URL/header mock dispatch inline — no opt-in flag needed.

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

  # ── T102: pipeline engine fires on pool path ──────────────────────

  test "T102 — pipeline injects header; upstream sees mutated headers", %{api_key: api_key} do
    # Creates a header-injection pipeline that adds `x-pipeline-injected: phase-g-h1`
    # for requests to path `/pipeline-inject-*`. The upstream (capture socket)
    # verifies the header arrives. Mirrors "adds multiple request headers" in
    # `protocol_features_test.exs` §"Pipelines - Request transformations"
    # but runs on the H1 pool path directly (T106 — no BFF fallback).

    path = "/pipeline-inject-#{System.unique_integer([:positive])}"
    test_id = "h1-pool-pipeline-#{System.unique_integer([:positive])}"

    {:ok, pipeline} =
      create_pipeline(
        @tenant_id,
        %{
          name: "h1-pool-add-header-pipeline-#{System.unique_integer([:positive])}",
          host_pattern: "*",
          conditions: [%{"type" => "path", "operator" => "equals", "value" => path}],
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"x-pipeline-injected" => "phase-g-h1"}
            }
          ]
        },
        api_key
      )

    on_exit(fn -> delete_pipeline(@tenant_id, pipeline.id, api_key) end)
    # Wait for the proxy to pick up the new pipeline.
    Process.sleep(500)

    # Raw TCP capture upstream — inspects the exact bytes the proxy sends.
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, upstream_port} = :inet.port(listen)

    upstream_task =
      Task.async(fn ->
        case :gen_tcp.accept(listen, 5_000) do
          {:ok, sock} ->
            received = BF.recv_response(sock, 3_000)
            body = "OK"

            :gen_tcp.send(
              sock,
              "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <>
                body
            )

            :gen_tcp.close(sock)
            :gen_tcp.close(listen)
            received

          {:error, :timeout} ->
            :gen_tcp.close(listen)
            ""
        end
      end)

    request =
      [
        "GET #{path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(upstream_task, 6_000)

    assert upstream_bytes != "",
           "Upstream received no bytes — proxy did not forward the request (pipeline_engine crash?)"

    assert String.contains?(upstream_bytes, "x-pipeline-injected: phase-g-h1"),
           "Upstream did NOT receive the pipeline-injected header.\n" <>
             "Expected 'x-pipeline-injected: phase-g-h1' in upstream request.\n" <>
             "Received upstream bytes:\n#{upstream_bytes}"
  end

  test "T102 — existing header mock still fires when pipeline runs first (ordering safety)",
       %{api_key: api_key} do
    # Regression guard: adding the pipeline engine pass before TestExecutor must NOT
    # break the T101 header-mock path. The mock matches on X-Port-Marker; a
    # pipeline that adds an unrelated header must not prevent the mock from firing.

    mock_path = "/h1-pool-pipeline-order-#{System.unique_integer([:positive])}"
    header_value = "ordering-safety-#{System.unique_integer([:positive])}"
    mock_body = "pipeline-first-mock-still-fires"
    test_id = "h1-pool-order-#{System.unique_integer([:positive])}"

    # Pipeline adds an unrelated header (does NOT touch X-Port-Marker).
    {:ok, pipeline} =
      create_pipeline(
        @tenant_id,
        %{
          name: "h1-pool-order-pipeline-#{System.unique_integer([:positive])}",
          host_pattern: "*",
          conditions: [%{"type" => "path", "operator" => "equals", "value" => mock_path}],
          request_transformations: [
            %{"type" => "headers", "add" => %{"x-added-by-pipeline" => "yes"}}
          ]
        },
        api_key
      )

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Pool-path ordering mock #{mock_path}",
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

    on_exit(fn ->
      delete_pipeline(@tenant_id, pipeline.id, api_key)
      delete_test(@tenant_id, mock.id, api_key)
    end)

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

    assert response =~ "200",
           "Mock did not fire after pipeline ran first. Response:\n#{response}"

    assert String.contains?(response, mock_body),
           "Mock body missing — mock may not have fired.\nResponse:\n#{response}"

    sentinel_result = Task.await(sentinel_task, 5_000)
    refute_receive :upstream_connected, 100

    assert sentinel_result == :no_connection,
           "Upstream was contacted — mock did not short-circuit as expected"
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

    # forwarding_mode removed; the reliable mock signal is the recorded test
    # execution (executed_test_id / test_executed), not the protocol.
    assert exchange.test_executed == true and exchange.executed_test_id == mock.id,
           "Pool-path mock fire must record the executed mock test — got test_executed=" <>
             "#{inspect(exchange.test_executed)} executed_test_id=#{inspect(exchange.executed_test_id)}"
  end

  # ------------------------------------------------------------------
  # Helpers (mirror streaming_mock_url_match_test.exs)
  # ------------------------------------------------------------------

  defp create_pipeline(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    body =
      Jason.encode!(%{
        data: %{
          type: "pipeline",
          attributes: attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id)
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        pipeline_id = get_in(response_body, ["data", "id"])
        # Invalidate the pipelines cache on the proxy via the admin API
        # so the new pipeline is picked up without waiting for a cache TTL.
        invalidate_pipelines_cache(tenant_id, api_key)
        {:ok, %{id: pipeline_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create pipeline: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"
    Req.delete(url, headers: auth_headers(api_key))
    invalidate_pipelines_cache(tenant_id, api_key)
    :ok
  end

  defp invalidate_pipelines_cache(tenant_id, api_key) do
    Req.post(
      "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api/system/invalidate-pipelines-cache",
      body: Jason.encode!(%{tenant_id: tenant_id}),
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"content-type", "application/json"}
      ]
    )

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
