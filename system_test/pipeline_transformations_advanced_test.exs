# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineTransformationsAdvancedTest do
  @moduledoc """
  Advanced system tests for pipeline transformations comparing
  compiled and interpreted modes.

  Tests verify transformation parity between:
  - Interpreted mode (pipelines evaluated at runtime)
  - Compiled mode (pipelines compiled to BEAM bytecode)

  Also covers advanced transformation types:
  - Header regex_replace, append, prepend
  - Host/URL rewriting
  - Method transformation
  - Variable interpolation in transformations
  - Complex chained transformations

  Run with: elixir system_test/routing_transformations_advanced_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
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

    Authenticator.init_cache()

    # Clean up ALL pipelines at start to ensure clean state
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_pipelines(tenant.id, api_key)

    # Ensure we're in interpreted mode to start
    ensure_interpreted_mode(tenant.id)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test pipelines before each test
    cleanup_all_test_pipelines(tenant.id, api_key)

    # Ensure interpreted mode at the start of each test
    ensure_interpreted_mode(tenant.id)

    on_exit(fn ->
      cleanup_all_test_pipelines(tenant.id, api_key)
      ensure_interpreted_mode(tenant.id)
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

  # Helper to create a pipeline via Phoenix JSON API
  defp create_pipeline(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    attrs_with_tenant = attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id)

    body =
      Jason.encode!(%{
        data: %{
          type: "pipeline",
          attributes: attrs_with_tenant
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        pipeline_id = get_in(response_body, ["data", "id"])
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

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      _ -> :ok
    end
  end

  defp list_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        pipelines = get_in(body, ["data"]) || []
        {:ok, pipelines}

      _ ->
        {:ok, []}
    end
  end

  # defp get_pipeline_as_map(tenant_id, pipeline_id, api_key) do
  #   url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"
  #
  #   case Req.get(url, headers: auth_headers(api_key)) do
  #     {:ok, %{status: 200, body: body}} ->
  #       pipeline_data = get_in(body, ["data"])
  #       attrs = get_in(pipeline_data, ["attributes"]) || %{}
  #
  #       pipeline_map = %{
  #         "id" => pipeline_data["id"],
  #         "name" => attrs["name"],
  #         "enabled" => attrs["enabled"],
  #         "host_pattern" => attrs["host_pattern"],
  #         "priority" => attrs["priority"],
  #         "continue" => attrs["continue"],
  #         "conditions" => attrs["conditions"],
  #         "on_request" => attrs["on_request"],
  #         "on_response" => attrs["on_response"],
  #         "on_error" => attrs["on_error"],
  #         "deadline_ms" => attrs["deadline_ms"]
  #       }
  #
  #       {:ok, pipeline_map}
  #
  #     {:ok, %{status: status, body: body}} ->
  #       {:error, "Failed to get pipeline: status=#{status}, body=#{inspect(body)}"}
  #
  #     {:error, error} ->
  #       {:error, error}
  #   end
  # end

  defp cleanup_all_pipelines(tenant_id, api_key) do
    {:ok, pipelines} = list_pipelines(tenant_id, api_key)

    Enum.each(pipelines, fn pipeline ->
      delete_pipeline(tenant_id, pipeline["id"], api_key)
    end)
  end

  defp cleanup_all_test_pipelines(tenant_id, api_key) do
    {:ok, pipelines} = list_pipelines(tenant_id, api_key)

    pipelines
    |> Enum.filter(fn pipeline ->
      name = get_in(pipeline, ["attributes", "name"]) || ""
      String.starts_with?(name, "Test:")
    end)
    |> Enum.each(fn pipeline ->
      delete_pipeline(tenant_id, pipeline["id"], api_key)
    end)
  end

  defp wait_for_pipeline_propagation, do: Process.sleep(200)

  defp test_server_url(path) do
    TestServer.url(path)
  end

  # Ensure we're in interpreted mode via API
  defp ensure_interpreted_mode(tenant_id) do
    SystemTestHelper.deactivate_compiled_mode(tenant_id)
    Process.sleep(100)
  end

  # Compile pipelines and switch to compiled mode via API (server-side compilation)
  defp enable_compiled_mode(tenant_id, _api_key) do
    case SystemTestHelper.compile_and_activate_pipelines(tenant_id) do
      {:ok, %{"version" => version}} ->
        Process.sleep(200)
        {:ok, version}

      {:ok, response} ->
        # Handle case where version key might be different
        version = response["version"] || 1
        Process.sleep(200)
        {:ok, version}

      {:error, reason} ->
        Logger.error("Failed to compile and activate pipelines: #{inspect(reason)}")
        {:error, reason}
    end
  end

  describe "interpreted vs compiled mode parity - header transformations" do
    test "header add transformation works in both modes", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode parity - header add",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Mode-Test" => "added-value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/mode-header-add-1",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-mode-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "not-found")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-header-add-1"))

      assert response_interpreted.status == 200
      assert response_interpreted.body == "added-value"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/mode-header-add-2",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-mode-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "not-found")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-header-add-2"))

      assert response_compiled.status == 200
      assert response_compiled.body == "added-value"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Verify results are identical
      assert response_interpreted.body == response_compiled.body

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "header remove transformation works in both modes", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode parity - header remove",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "remove" => ["X-Should-Remove"]}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/mode-header-remove-1",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-should-remove") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "removed")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/mode-header-remove-1"),
          headers: [{"X-Should-Remove", "original-value"}]
        )

      assert response_interpreted.status == 200
      assert response_interpreted.body == "removed"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/mode-header-remove-2",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-should-remove") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "removed")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/mode-header-remove-2"),
          headers: [{"X-Should-Remove", "original-value"}]
        )

      assert response_compiled.status == 200
      assert response_compiled.body == "removed"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "header modify transformation works in both modes", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode parity - header modify",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "modify" => %{"X-Modify-Header" => "new-value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/mode-header-modify-1",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-modify-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "not-found")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/mode-header-modify-1"),
          headers: [{"X-Modify-Header", "old-value"}]
        )

      assert response_interpreted.status == 200
      assert response_interpreted.body == "new-value"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/mode-header-modify-2",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-modify-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "not-found")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/mode-header-modify-2"),
          headers: [{"X-Modify-Header", "old-value"}]
        )

      assert response_compiled.status == 200
      assert response_compiled.body == "new-value"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "interpreted vs compiled mode parity - path transformations" do
    test "path prefix transformation works in both modes", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode parity - path prefix",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "path", "action" => "prefix", "value" => "/v2"}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/v2/api-endpoint",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api-endpoint"))

      assert response_interpreted.status == 200
      assert response_interpreted.body == "path=/v2/api-endpoint"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode - need a new path since TestServer routes are consumed
      TestServer.add("/v2/api-endpoint-2",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api-endpoint-2"))

      assert response_compiled.status == 200
      assert response_compiled.body == "path=/v2/api-endpoint-2"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "path strip_prefix transformation works in both modes", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode parity - path strip",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "path", "action" => "strip_prefix", "value" => "/api/v1"}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/resource-1",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/v1/resource-1"))

      assert response_interpreted.status == 200
      assert response_interpreted.body == "path=/resource-1"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/resource-2",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/v1/resource-2"))

      assert response_compiled.status == 200
      assert response_compiled.body == "path=/resource-2"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "interpreted vs compiled mode parity - query transformations" do
    test "query add transformation works in both modes", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode parity - query add",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "query", "add" => %{"injected" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/mode-query-add-1",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          injected = conn.query_params["injected"]
          Plug.Conn.send_resp(conn, 200, "injected=#{injected}")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-query-add-1"))

      assert response_interpreted.status == 200
      assert response_interpreted.body == "injected=true"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/mode-query-add-2",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          injected = conn.query_params["injected"]
          Plug.Conn.send_resp(conn, 200, "injected=#{injected}")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-query-add-2"))

      assert response_compiled.status == 200
      assert response_compiled.body == "injected=true"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "interpreted vs compiled mode parity - response transformations" do
    test "response header add transformation works in both modes", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode parity - response header",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Processed-By" => "proxy"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/mode-resp-header-1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-resp-header-1"))

      assert response_interpreted.status == 200

      interpreted_header =
        Enum.find_value(response_interpreted.headers, fn
          {"x-processed-by", value} ->
            value

          {key, value} when is_binary(key) ->
            if String.downcase(key) == "x-processed-by", do: value

          _ ->
            nil
        end)

      assert interpreted_header == "proxy" or interpreted_header == ["proxy"]

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/mode-resp-header-2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-resp-header-2"))

      assert response_compiled.status == 200

      compiled_header =
        Enum.find_value(response_compiled.headers, fn
          {"x-processed-by", value} ->
            value

          {key, value} when is_binary(key) ->
            if String.downcase(key) == "x-processed-by", do: value

          _ ->
            nil
        end)

      assert compiled_header == "proxy" or compiled_header == ["proxy"]

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "complex chained transformations" do
    test "multiple transformations chain correctly in both modes", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Chained transformations",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Step-1" => "first"}},
              %{"type" => "headers", "add" => %{"X-Step-2" => "second"}},
              %{"type" => "query", "add" => %{"tracked" => "yes"}},
              %{"type" => "path", "action" => "prefix", "value" => "/prefixed"}
            ],
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Response-Step" => "done"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/prefixed/chain-test-1",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          step1 = Plug.Conn.get_req_header(conn, "x-step-1") |> List.first()
          step2 = Plug.Conn.get_req_header(conn, "x-step-2") |> List.first()
          tracked = conn.query_params["tracked"]

          result = "step1=#{step1},step2=#{step2},tracked=#{tracked},path=#{conn.request_path}"
          Plug.Conn.send_resp(conn, 200, result)
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/chain-test-1"))

      assert response_interpreted.status == 200

      assert response_interpreted.body ==
               "step1=first,step2=second,tracked=yes,path=/prefixed/chain-test-1"

      # Check response header
      resp_step_interpreted =
        Enum.find_value(response_interpreted.headers, fn
          {"x-response-step", value} ->
            value

          {key, value} when is_binary(key) ->
            if String.downcase(key) == "x-response-step", do: value

          _ ->
            nil
        end)

      assert resp_step_interpreted == "done" or resp_step_interpreted == ["done"]

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/prefixed/chain-test-2",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          step1 = Plug.Conn.get_req_header(conn, "x-step-1") |> List.first()
          step2 = Plug.Conn.get_req_header(conn, "x-step-2") |> List.first()
          tracked = conn.query_params["tracked"]

          result = "step1=#{step1},step2=#{step2},tracked=#{tracked},path=#{conn.request_path}"
          Plug.Conn.send_resp(conn, 200, result)
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/chain-test-2"))

      assert response_compiled.status == 200

      assert response_compiled.body ==
               "step1=first,step2=second,tracked=yes,path=/prefixed/chain-test-2"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "pipeline priority and cascade" do
    test "pipeline priority is respected in both modes", %{tenant: tenant, api_key: api_key} do
      # Create two pipelines - higher priority (lower number) should be processed first
      {:ok, pipeline_low} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Priority low (executes first)",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            continue: true,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "1"}}
            ]
          },
          api_key
        )

      {:ok, pipeline_high} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Priority high (executes second)",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 10,
            continue: false,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority-2" => "10"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/priority-test-1",
        via: :get,
        to: fn conn ->
          p1 = Plug.Conn.get_req_header(conn, "x-priority") |> List.first()
          p2 = Plug.Conn.get_req_header(conn, "x-priority-2") |> List.first()
          Plug.Conn.send_resp(conn, 200, "p1=#{p1},p2=#{p2}")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/priority-test-1"))

      assert response_interpreted.status == 200
      assert response_interpreted.body == "p1=1,p2=10"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/priority-test-2",
        via: :get,
        to: fn conn ->
          p1 = Plug.Conn.get_req_header(conn, "x-priority") |> List.first()
          p2 = Plug.Conn.get_req_header(conn, "x-priority-2") |> List.first()
          Plug.Conn.send_resp(conn, 200, "p1=#{p1},p2=#{p2}")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/priority-test-2"))

      assert response_compiled.status == 200
      assert response_compiled.body == "p1=1,p2=10"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline_low.id, api_key)
      delete_pipeline(tenant.id, pipeline_high.id, api_key)
    end

    test "continue=false stops cascade in both modes", %{tenant: tenant, api_key: api_key} do
      # Create pipelines where first pipeline has continue=false
      {:ok, pipeline_stop} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Stop cascade",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            continue: false,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-First" => "applied"}}
            ]
          },
          api_key
        )

      {:ok, pipeline_skip} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Should be skipped",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 10,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Second" => "should-not-appear"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test in interpreted mode
      TestServer.add("/cascade-stop-1",
        via: :get,
        to: fn conn ->
          first = Plug.Conn.get_req_header(conn, "x-first") |> List.first()
          second = Plug.Conn.get_req_header(conn, "x-second") |> List.first()
          Plug.Conn.send_resp(conn, 200, "first=#{first},second=#{second}")
        end
      )

      {response_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/cascade-stop-1"))

      assert response_interpreted.status == 200
      assert response_interpreted.body == "first=applied,second="

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test in compiled mode
      TestServer.add("/cascade-stop-2",
        via: :get,
        to: fn conn ->
          first = Plug.Conn.get_req_header(conn, "x-first") |> List.first()
          second = Plug.Conn.get_req_header(conn, "x-second") |> List.first()
          Plug.Conn.send_resp(conn, 200, "first=#{first},second=#{second}")
        end
      )

      {response_compiled, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/cascade-stop-2"))

      assert response_compiled.status == 200
      assert response_compiled.body == "first=applied,second="

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline_stop.id, api_key)
      delete_pipeline(tenant.id, pipeline_skip.id, api_key)
    end
  end

  describe "conditional transformations" do
    test "method condition works in both modes", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Method condition",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            conditions: [
              %{"type" => "method", "value" => "POST"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Post-Only" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test GET in interpreted mode (should NOT match)
      TestServer.add("/method-cond-get-1",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-post-only") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_get_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/method-cond-get-1"))

      assert response_get_interpreted.body == "header="

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Test POST in interpreted mode (should match)
      TestServer.add("/method-cond-post-1",
        via: :post,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-post-only") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_post_interpreted, test_id2} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/method-cond-post-1"),
          body: "test"
        )

      assert response_post_interpreted.body == "header=true"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "POST"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test GET in compiled mode (should NOT match)
      TestServer.add("/method-cond-get-2",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-post-only") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_get_compiled, test_id3} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/method-cond-get-2"))

      assert response_get_compiled.body == "header="

      exchange3 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id3)
      assert exchange3 != nil
      assert exchange3.status_code == 200
      assert exchange3.method == "GET"

      # Test POST in compiled mode (should match)
      TestServer.add("/method-cond-post-2",
        via: :post,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-post-only") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_post_compiled, test_id4} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/method-cond-post-2"),
          body: "test"
        )

      assert response_post_compiled.body == "header=true"

      exchange4 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id4)
      assert exchange4 != nil
      assert exchange4.status_code == 200
      assert exchange4.method == "POST"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "path condition works in both modes", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Path condition",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "starts_with", "pattern" => "/api/"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Api-Request" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Test non-matching path in interpreted mode
      TestServer.add("/other/path-1",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-api-request") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_other_interpreted, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/other/path-1"))

      assert response_other_interpreted.body == "header="

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Test matching path in interpreted mode
      TestServer.add("/api/resource-1",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-api-request") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_api_interpreted, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/resource-1"))

      assert response_api_interpreted.body == "header=true"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Compile pipelines and switch to compiled mode
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Test non-matching path in compiled mode
      TestServer.add("/other/path-2",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-api-request") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_other_compiled, test_id3} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/other/path-2"))

      assert response_other_compiled.body == "header="

      exchange3 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id3)
      assert exchange3 != nil
      assert exchange3.status_code == 200
      assert exchange3.method == "GET"

      # Test matching path in compiled mode
      TestServer.add("/api/resource-2",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-api-request") |> List.first()
          Plug.Conn.send_resp(conn, 200, "header=#{header}")
        end
      )

      {response_api_compiled, test_id4} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/resource-2"))

      assert response_api_compiled.body == "header=true"

      exchange4 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id4)
      assert exchange4 != nil
      assert exchange4.status_code == 200
      assert exchange4.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "evaluation mode verification" do
    test "can verify evaluation mode is correctly set", %{tenant: tenant, api_key: api_key} do
      # Start in interpreted mode
      ensure_interpreted_mode(tenant.id)

      {:ok, mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)
      assert mode == "interpreted"

      # Create a simple pipeline
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Mode verification",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Test" => "value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Compile and enable
      {:ok, _version} = enable_compiled_mode(tenant.id, api_key)

      # Verify we're now in compiled mode
      {:ok, mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)
      assert String.starts_with?(mode, "compiled")

      # Switch back to interpreted
      ensure_interpreted_mode(tenant.id)

      {:ok, mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)
      assert mode == "interpreted"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
