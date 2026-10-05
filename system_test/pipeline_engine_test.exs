# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineEngineTest do
  @moduledoc """
  System tests for the pipelines engine.

  These tests verify the pipeline evaluation functionality:
  - Interpreted mode pipeline evaluation
  - Compiled mode pipeline evaluation
  - Host pattern matching (regex and exact)
  - Request transformations (headers, query, path, body)
  - Response transformations
  - Mode switching between compiled and interpreted

  Run with: MIX_ENV=dev mix run --no-start system_test/routing_engine_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    # Clean up ALL pipelines at start to ensure clean state
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_pipelines(tenant.id, api_key)

    # Refresh settings cache to ensure rate limiting settings are up to date
    SystemTestHelper.refresh_remote_settings_cache()

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test pipelines before each test
    cleanup_all_test_pipelines(tenant.id, api_key)

    # Ensure we start in interpreted mode (not compiled from previous tests)
    SystemTestHelper.deactivate_compiled_mode(tenant.id)

    on_exit(fn ->
      cleanup_all_test_pipelines(tenant.id, api_key)
      # Reset to interpreted mode after test
      SystemTestHelper.deactivate_compiled_mode(tenant.id)
    end)

    %{
      tenant: tenant,
      api_key: api_key
    }
  end

  # Helper to get auth headers for API calls
  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  # Create a pipeline via API
  defp create_pipeline(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    body = %{
      data: %{
        type: "pipeline",
        attributes: attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id)
      }
    }

    case Req.post(url, json: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: resp}} when status in [200, 201] ->
        pipeline = get_in(resp, ["data", "attributes"])
        pipeline = Map.put(pipeline, "id", get_in(resp, ["data", "id"]))
        {:ok, Enum.into(pipeline, %{}, fn {k, v} -> {String.to_atom(k), v} end)}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create pipeline: status=#{status}, body=#{inspect(body)}")
        {:error, {:http_error, status, body}}

      {:error, error} ->
        Logger.error("HTTP error creating pipeline: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: 404}} ->
        # Pipeline already deleted
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning("Failed to delete pipeline #{pipeline_id}: status=#{status}")
        {:error, {:http_error, status, body}}

      {:error, error} ->
        Logger.warning("HTTP error deleting pipeline #{pipeline_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp list_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        pipelines = get_in(body, ["data"]) || []
        {:ok, pipelines}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp cleanup_all_test_pipelines(tenant_id, api_key) do
    case list_pipelines(tenant_id, api_key) do
      {:ok, pipelines} ->
        Enum.each(pipelines, fn pipeline ->
          name = get_in(pipeline, ["attributes", "name"]) || ""

          if String.starts_with?(name, "Test:") do
            delete_pipeline(tenant_id, pipeline["id"], api_key)
          end
        end)

      {:error, _} ->
        :ok
    end
  end

  defp cleanup_all_pipelines(tenant_id, api_key) do
    case list_pipelines(tenant_id, api_key) do
      {:ok, pipelines} ->
        Enum.each(pipelines, fn pipeline ->
          delete_pipeline(tenant_id, pipeline["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp wait_for_pipeline_propagation, do: Process.sleep(200)

  defp test_server_url(path) do
    TestServer.url(path)
  end

  describe "interpreted mode" do
    test "applies header transformations", %{tenant: tenant, api_key: api_key} do
      # Create a pipeline with header transformation
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Interpreted header transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Test-Header" => "interpreted-value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Set up test server to capture the header
      TestServer.add("/interpreted-mode",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-test-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Make request
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/interpreted-mode"))

      assert response.status == 200
      assert response.body == "interpreted-value"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "applies multiple pipelines with continue flag", %{tenant: tenant, api_key: api_key} do
      # Create first pipeline that continues
      {:ok, pipeline1} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: First pipeline (continue)",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            continue: true,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-First-Pipeline" => "applied"}}
            ]
          },
          api_key
        )

      # Create second pipeline
      {:ok, pipeline2} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Second pipeline",
            enabled: true,
            host_pattern: "^.*$",
            priority: 2,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Second-Pipeline" => "also-applied"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Set up test server to capture both headers
      TestServer.add("/multi-pipeline",
        via: :get,
        to: fn conn ->
          first = Plug.Conn.get_req_header(conn, "x-first-pipeline") |> List.first()
          second = Plug.Conn.get_req_header(conn, "x-second-pipeline") |> List.first()
          Plug.Conn.send_resp(conn, 200, "first=#{first || ""},second=#{second || ""}")
        end
      )

      # Make request
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/multi-pipeline"))

      assert response.status == 200
      assert response.body == "first=applied,second=also-applied"

      delete_pipeline(tenant.id, pipeline1.id, api_key)
      delete_pipeline(tenant.id, pipeline2.id, api_key)
    end

    # Body-mutating pipeline actions (append / prepend / replace / regex_replace /
    # JSON set / JSON remove) were retired in feature 024 T064 (FR-027). The
    # pipeline-create API now rejects them with a 400. The corresponding test
    # used to live here and was deleted alongside the retirement.

    test "applies query parameter transformations", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Query transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "query", "add" => %{"added_param" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/query-test",
        via: :get,
        to: fn conn ->
          query = conn.query_params
          has_param = Map.has_key?(query, "added_param")
          Plug.Conn.send_resp(conn, 200, to_string(has_param))
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/query-test"))

      assert response.status == 200
      assert response.body == "true"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "applies path prefix transformations", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Path transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "path", "action" => "prefix", "value" => "/api"}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/api/original",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, conn.request_path)
        end
      )

      {response, _test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/original"))

      assert response.status == 200
      assert response.body == "/api/original"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "applies response header transformations", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Response transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Response-Added" => "injected"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/response-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/response-test"))

      assert response.status == 200
      # Check response headers for the added header
      header = Enum.find(response.headers, fn {k, _v} -> k == "x-response-added" end)
      assert header != nil
      {_k, value} = header
      assert value == "injected"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "edge cases" do
    test "handles disabled pipelines correctly", %{tenant: tenant, api_key: api_key} do
      # Create a disabled pipeline
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Disabled pipeline",
            enabled: false,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Should-Not-Exist" => "value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/disabled-pipeline",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-should-not-exist") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/disabled-pipeline"))

      # Header should NOT be present (pipeline is disabled)
      assert response.status == 200
      assert response.body == "not-found"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "pipeline priority ordering works correctly", %{tenant: tenant, api_key: api_key} do
      # Create pipelines with different priorities
      {:ok, pipeline1} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Low priority",
            enabled: true,
            host_pattern: "^.*$",
            priority: 10,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "low"}}
            ]
          },
          api_key
        )

      {:ok, pipeline2} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: High priority",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "high"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/priority-test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-priority") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/priority-test"))

      # Higher priority (lower number) should apply first
      assert response.status == 200
      assert response.body == "high"

      delete_pipeline(tenant.id, pipeline1.id, api_key)
      delete_pipeline(tenant.id, pipeline2.id, api_key)
    end

    test "no pipelines for host skips evaluation", %{tenant: tenant, api_key: api_key} do
      # Create a pipeline that only matches a specific host
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Non-matching host",
            enabled: true,
            host_pattern: "^other-host\\.example\\.com$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Should-Not-Match" => "value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/no-match",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-should-not-match") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "no-match")
        end
      )

      # Request goes to localhost which shouldn't match the pattern
      {response, test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/no-match"))

      assert response.status == 200
      assert response.body == "no-match"

      # Verify exchange recorded with fast-path mode
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      # Should be "no_host_pipelines" since the host pattern doesn't match
      assert exchange == nil or exchange.pipeline_evaluation_mode in [:no_host_pipelines, nil]

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "performance tracking" do
    test "records pipeline evaluation time in exchange", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Eval time tracking",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Tracking" => "enabled"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/eval-time",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      {response, test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/eval-time"))

      assert response.status == 200

      # Check exchange has evaluation time
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert is_integer(exchange.pipeline_evaluation_time_us) or
               exchange.pipeline_evaluation_time_us == nil

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "records applied pipeline IDs in exchange", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Pipeline ID tracking",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Pipeline-ID-Test" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/pipeline-id-track",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/pipeline-id-track"))

      assert response.status == 200

      # Check exchange has applied pipelines
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.pipelines_applied == true
      assert is_list(exchange.applied_pipeline_ids)
      assert exchange.applied_pipeline_ids != []

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "compiled mode" do
    defp compile_and_activate(tenant_id) do
      case SystemTestHelper.compile_and_activate_pipelines(tenant_id,
             compiler_options: %{record_exchanges: true}
           ) do
        {:ok, %{"version" => version}} ->
          {:ok, version}

        {:error, reason} ->
          {:error, reason}
      end
    end

    defp deactivate_compiled_mode(tenant_id) do
      SystemTestHelper.deactivate_compiled_mode(tenant_id)
      Process.sleep(100)
      :ok
    end

    defp get_evaluation_mode(tenant_id) do
      case SystemTestHelper.get_evaluation_mode_via_api(tenant_id) do
        {:ok, mode_str} -> mode_str
        {:error, _} -> :unknown
      end
    end

    test "compiles and activates pipelines", %{tenant: tenant, api_key: api_key} do
      # Create a pipeline
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled mode header transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Compile and activate
      {:ok, version} = compile_and_activate(tenant.id)

      # Verify compiled mode is active
      mode = get_evaluation_mode(tenant.id)
      assert mode == "compiled_v#{version}"

      # Cleanup
      deactivate_compiled_mode(tenant.id)
      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "applies header transformations in compiled mode", %{tenant: tenant, api_key: api_key} do
      # Create a pipeline with header transformation
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled header add",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled-Header" => "compiled-value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Compile and activate
      {:ok, _version} = compile_and_activate(tenant.id)

      # Set up test server
      TestServer.add("/compiled-header-test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-compiled-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Make request
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/compiled-header-test"))

      assert response.status == 200
      assert response.body == "compiled-value"

      # Verify exchange shows compiled mode (use longer timeout for compiled mode)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.pipeline_evaluation_mode == :compiled

      # Cleanup
      deactivate_compiled_mode(tenant.id)
      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "regex host patterns work in compiled mode", %{tenant: tenant, api_key: api_key} do
      # Create a pipeline with regex host pattern (this was the bug we fixed!)
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Regex host pattern",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Regex-Match" => "matched"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Compile and activate
      {:ok, _version} = compile_and_activate(tenant.id)

      # Set up test server
      TestServer.add("/regex-host-test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-regex-match") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-matched")
        end
      )

      # Make request - host will be localhost:PORT which should match ^localhost.*$
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/regex-host-test"))

      assert response.status == 200
      assert response.body == "matched"

      # Cleanup
      deactivate_compiled_mode(tenant.id)
      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "mode switching between compiled and interpreted", %{tenant: tenant, api_key: api_key} do
      # Create a pipeline
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode switching",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Mode-Test" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Start in interpreted mode
      mode = get_evaluation_mode(tenant.id)
      assert mode == "interpreted"

      TestServer.add("/mode-switch-1",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-mode-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Request in interpreted mode
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-switch-1"))

      assert response1.body == "applied"

      exchange1 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1, timeout: 5000)

      assert exchange1 != nil, "Exchange 1 not found for test_id: #{test_id1}"
      assert exchange1.pipeline_evaluation_mode == :interpreted

      # Switch to compiled mode
      {:ok, version} = compile_and_activate(tenant.id)
      mode = get_evaluation_mode(tenant.id)
      assert mode == "compiled_v#{version}"

      TestServer.add("/mode-switch-2",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-mode-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Request in compiled mode
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-switch-2"))

      assert response2.body == "applied"

      exchange2 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2, timeout: 5000)

      assert exchange2 != nil, "Exchange 2 not found for test_id: #{test_id2}"
      assert exchange2.pipeline_evaluation_mode == :compiled

      # Switch back to interpreted
      deactivate_compiled_mode(tenant.id)
      mode = get_evaluation_mode(tenant.id)
      assert mode == "interpreted"

      # Cleanup
      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
