# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelinesTest do
  @moduledoc """
  System tests for pipelines functionality.
  Tests pipeline matching, request/response transformations, and execution recording.

  These tests create pipelines via the Phoenix JSON API, which ensures the proxy server's
  cache is properly invalidated when pipelines are created/deleted.

  Run with: ./system_test/run_system_test.sh system_test/pipelines_test.exs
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
    # (in case of leftover pipelines from previous failed runs)
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_pipelines(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()
    _proxy_user = SystemTestHelper.get_system_test_proxy_user()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test pipelines before each test
    cleanup_all_test_pipelines(tenant.id, api_key)

    on_exit(fn ->
      # Clean up after each test
      cleanup_all_test_pipelines(tenant.id, api_key)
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

    # Include tenant_id in attributes as required by the API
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

  # Helper to delete a pipeline via Phoenix JSON API
  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: 404}} ->
        # Already deleted, that's fine
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to delete pipeline #{pipeline_id}: status=#{status}, body=#{inspect(body)}"
        )

        {:error, body}

      {:error, error} ->
        Logger.warning("Failed to delete pipeline #{pipeline_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # Helper to list pipelines via Phoenix JSON API
  defp list_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        pipelines = get_in(body, ["data"]) || []
        {:ok, pipelines}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, body: body}}

      {:error, error} ->
        {:error, error}
    end
  end

  # Clean up all test pipelines (those with names starting with "Test:")
  defp cleanup_all_test_pipelines(tenant_id, api_key) do
    case list_pipelines(tenant_id, api_key) do
      {:ok, pipelines} ->
        pipelines
        |> Enum.filter(fn pipeline ->
          name = get_in(pipeline, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn pipeline ->
          delete_pipeline(tenant_id, pipeline["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  # Clean up ALL pipelines for the tenant (used in setup_all for clean slate)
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

  defp test_server_url(path) do
    TestServer.url(path)
  end

  # Give the proxy a moment to pick up the new pipeline
  defp wait_for_pipeline_propagation do
    Process.sleep(500)
  end

  describe "pipeline matching by host pattern" do
    test "matches requests by host pattern regex", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Match localhost",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Matched-Host" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          matched = Plug.Conn.get_req_header(conn, "x-matched-host")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"matched" => List.first(matched)}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["matched"] == "true"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "does not match when host pattern doesn't match", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Match example.com only",
            enabled: true,
            host_pattern: "^example\\.com$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Matched" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          matched = Plug.Conn.get_req_header(conn, "x-matched")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"matched" => List.first(matched)}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["matched"] == nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "pipeline matching by path condition" do
    test "matches by path equals condition", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Match exact path",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Path-Matched" => "exact"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/api/users",
        via: :get,
        to: fn conn ->
          matched = Plug.Conn.get_req_header(conn, "x-path-matched")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"matched" => List.first(matched)}))
        end
      )

      TestServer.add("/api/posts",
        via: :get,
        to: fn conn ->
          matched = Plug.Conn.get_req_header(conn, "x-path-matched")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"matched" => List.first(matched)}))
        end
      )

      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/users"))

      body1 = Jason.decode!(response1.body)
      assert body1["matched"] == "exact"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/posts"))

      body2 = Jason.decode!(response2.body)
      assert body2["matched"] == nil

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "pipeline matching by method condition" do
    test "matches by HTTP method", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Match POST only",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "method", "operator" => "equals", "value" => "POST"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Is-Post" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :post,
        to: fn conn ->
          is_post = Plug.Conn.get_req_header(conn, "x-is-post")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"is_post" => List.first(is_post)}))
        end
      )

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          is_post = Plug.Conn.get_req_header(conn, "x-is-post")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"is_post" => List.first(is_post)}))
        end
      )

      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :post,
          body: "test"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["is_post"] == "true"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "POST"

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["is_post"] == nil

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "request transformations - headers" do
    test "adds headers to request", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Add headers",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{
                "type" => "headers",
                "add" => %{
                  "X-Custom-Header" => "custom-value",
                  "X-Another" => "another-value"
                }
              }
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          custom = Plug.Conn.get_req_header(conn, "x-custom-header")
          another = Plug.Conn.get_req_header(conn, "x-another")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "custom" => List.first(custom),
              "another" => List.first(another)
            })
          )
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      body = Jason.decode!(response.body)
      assert body["custom"] == "custom-value"
      assert body["another"] == "another-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "removes headers from request", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Remove headers",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{
                "type" => "headers",
                "remove" => ["x-remove-me", "x-also-remove"]
              }
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          remove_me = Plug.Conn.get_req_header(conn, "x-remove-me")
          also_remove = Plug.Conn.get_req_header(conn, "x-also-remove")
          keep_me = Plug.Conn.get_req_header(conn, "x-keep-me")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "remove_me" => List.first(remove_me),
              "also_remove" => List.first(also_remove),
              "keep_me" => List.first(keep_me)
            })
          )
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          headers: [
            {"X-Remove-Me", "should-be-gone"},
            {"X-Also-Remove", "also-gone"},
            {"X-Keep-Me", "still-here"}
          ]
        )

      body = Jason.decode!(response.body)
      assert body["remove_me"] == nil
      assert body["also_remove"] == nil
      assert body["keep_me"] == "still-here"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "response transformations - headers" do
    test "adds headers to response", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Add response headers",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            response_transformations: [
              %{
                "type" => "headers",
                "add" => %{"X-Response-Custom" => "response-value"}
              }
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      assert response.status == 200

      custom_header =
        Enum.find(response.headers, fn {k, _v} ->
          String.downcase(k) == "x-response-custom"
        end)

      assert custom_header != nil
      {_, value} = custom_header
      assert value == "response-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "removes headers from response", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Remove response headers",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            response_transformations: [
              %{
                "type" => "headers",
                "remove" => ["x-server-internal"]
              }
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-server-internal", "secret-info")
          |> Plug.Conn.put_resp_header("x-public", "visible")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      assert response.status == 200

      internal_header =
        Enum.find(response.headers, fn {k, _v} ->
          String.downcase(k) == "x-server-internal"
        end)

      assert internal_header == nil

      public_header =
        Enum.find(response.headers, fn {k, _v} ->
          String.downcase(k) == "x-public"
        end)

      assert public_header != nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "disabled pipelines" do
    test "disabled pipelines are not applied", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Disabled pipeline",
            enabled: false,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Should-Not-Apply" => "true"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-should-not-apply")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"applied" => List.first(header)}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      body = Jason.decode!(response.body)
      assert body["applied"] == nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "pipeline priority ordering" do
    test "lower priority number takes precedence", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline_low} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Low priority",
            enabled: true,
            host_pattern: "^.*$",
            priority: 2,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Pipeline" => "low"}}
            ]
          },
          api_key
        )

      {:ok, pipeline_high} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: High priority",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Pipeline" => "high"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          pipeline_value = Plug.Conn.get_req_header(conn, "x-pipeline")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"pipeline" => List.first(pipeline_value)}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      body = Jason.decode!(response.body)
      assert body["pipeline"] == "high"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline_low.id, api_key)
      delete_pipeline(tenant.id, pipeline_high.id, api_key)
    end
  end

  describe "continue flag behavior" do
    test "continue flag allows multiple pipelines to apply", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline1} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: First pipeline",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            continue: true,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-First" => "applied"}}
            ]
          },
          api_key
        )

      {:ok, pipeline2} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Second pipeline",
            enabled: true,
            host_pattern: "^.*$",
            priority: 2,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Second" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          first = Plug.Conn.get_req_header(conn, "x-first")
          second = Plug.Conn.get_req_header(conn, "x-second")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "first" => List.first(first),
              "second" => List.first(second)
            })
          )
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/test"))

      body = Jason.decode!(response.body)
      assert body["first"] == "applied"
      assert body["second"] == "applied"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline1.id, api_key)
      delete_pipeline(tenant.id, pipeline2.id, api_key)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
