# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProxyUserCompiledPipelinesVersionTest do
  @moduledoc """
  System tests for per-proxy-user pipeline version selection.

  Tests that proxy users can override the tenant's active pipeline version:
  - compiled_pipelines_version: nil  -> uses tenant default (active_version from CompilationStatus)
  - compiled_pipelines_version: 0    -> forces interpreted mode
  - compiled_pipelines_version: N    -> uses specific compiled version N

  Run with: ./system_test/run_system_test.sh system_test/proxy_user_compiled_pipelines_version_test.exs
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

    # Refresh settings cache
    SystemTestHelper.refresh_remote_settings_cache()

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test pipelines before each test
    cleanup_all_test_pipelines(tenant.id, api_key)

    # Reset proxy user's compiled_pipelines_version to nil (tenant default)
    update_proxy_user_pipeline_version(proxy_user.id, tenant.id, nil)

    # Ensure we start in interpreted mode
    SystemTestHelper.deactivate_compiled_mode(tenant.id)

    on_exit(fn ->
      # Reset proxy user's compiled_pipelines_version
      update_proxy_user_pipeline_version(proxy_user.id, tenant.id, nil)

      # Clean up test pipelines
      cleanup_all_test_pipelines(tenant.id, api_key)

      # Reset to interpreted mode
      SystemTestHelper.deactivate_compiled_mode(tenant.id)
    end)

    %{
      tenant: tenant,
      proxy_user: proxy_user,
      api_key: api_key
    }
  end

  describe "per-proxy-user pipeline version override" do
    test "nil compiled_pipelines_version uses tenant default (interpreted)", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Create a pipeline with header transformation
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Default version (interpreted)",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Pipeline-Version-Test" => "interpreted-default"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/pipeline-version-default",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-pipeline-version-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # proxy_user has compiled_pipelines_version: nil -> should use tenant default (interpreted)
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/pipeline-version-default"))

      assert response.status == 200
      assert response.body == "interpreted-default"

      # Verify exchange shows interpreted mode
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.pipeline_evaluation_mode == :interpreted
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "nil compiled_pipelines_version uses tenant default (compiled)", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Create a pipeline
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Default version (compiled)",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Pipeline-Version-Test" => "compiled-default"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Compile and activate pipelines as tenant default
      {:ok, _version} = compile_and_activate(tenant.id)

      TestServer.add("/pipeline-version-compiled-default",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-pipeline-version-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # proxy_user has compiled_pipelines_version: nil -> should use tenant default (compiled)
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/pipeline-version-compiled-default"))

      assert response.status == 200
      assert response.body == "compiled-default"

      # Verify exchange shows compiled mode
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.pipeline_evaluation_mode == :compiled
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      deactivate_compiled_mode(tenant.id)
      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    # The subject is a per-proxy-user override on `system_test_user`, whose
    # auth_methods are [:ip]. A fronted proxy endpoint (companion relay) sees
    # the relay's address, and the preamble's asserted client-ip is
    # attribution-only by decision Q2 — it never satisfies :ip auth — so this
    # proxy user can never be the one serving the request. Excluded in the
    # credential-less identity modes, like every other ip-auth-subject test.
    @tag :requires_ip_auth
    test "compiled_pipelines_version 0 forces interpreted mode even when tenant has compiled active", %{
      tenant: tenant,
      proxy_user: proxy_user,
      api_key: api_key
    } do
      # Create a pipeline
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Force interpreted",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Force-Interpreted" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Compile and activate pipelines as tenant default
      {:ok, _version} = compile_and_activate(tenant.id)

      # Set proxy user to force interpreted mode (compiled_pipelines_version: 0)
      update_proxy_user_pipeline_version(proxy_user.id, tenant.id, 0)

      TestServer.add("/force-interpreted",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-force-interpreted") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/force-interpreted"))

      assert response.status == 200
      assert response.body == "yes"

      # Verify exchange shows interpreted mode (forced by proxy user override)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.pipeline_evaluation_mode == :interpreted
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      deactivate_compiled_mode(tenant.id)
      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    @tag :requires_ip_auth
    test "specific compiled_pipelines_version uses that compiled version", %{
      tenant: tenant,
      proxy_user: proxy_user,
      api_key: api_key
    } do
      # Create a pipeline with v1 transformation
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Specific version v1",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Version-Header" => "v1-value"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      # Compile version 1
      {:ok, version1} = compile_and_activate(tenant.id)

      # Now update the pipeline to create a different v2
      update_pipeline(
        tenant.id,
        pipeline.id,
        %{
          request_transformations: [
            %{"type" => "headers", "add" => %{"X-Version-Header" => "v2-value"}}
          ]
        },
        api_key
      )

      wait_for_pipeline_propagation()

      # Compile version 2 and set as tenant default
      {:ok, version2} = compile_and_activate(tenant.id)
      assert version2 > version1

      # Set proxy user to use version 1 specifically
      update_proxy_user_pipeline_version(proxy_user.id, tenant.id, version1)

      TestServer.add("/specific-version",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-version-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/specific-version"))

      assert response.status == 200
      # Should use v1 (per-user override), not v2 (tenant default)
      assert response.body == "v1-value"

      # Verify exchange shows compiled mode with version 1
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.pipeline_evaluation_mode == :compiled
      assert exchange.compiled_pipelines_version == version1
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      deactivate_compiled_mode(tenant.id)
      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  # --- Helper functions ---

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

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

  defp update_pipeline(tenant_id, pipeline_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    body = %{
      data: %{
        type: "pipeline",
        id: pipeline_id,
        attributes: SystemTestHelper.with_steps(attrs)
      }
    }

    case Req.patch(url, json: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to update pipeline #{pipeline_id}: status=#{status}, body=#{inspect(body)}")
        {:error, {:http_error, status, body}}

      {:error, error} ->
        Logger.error("HTTP error updating pipeline #{pipeline_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
      {:error, error} -> {:error, error}
    end
  end

  defp list_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, get_in(body, ["data"]) || []}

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

  defp compile_and_activate(tenant_id) do
    case SystemTestHelper.compile_and_activate_pipelines(tenant_id) do
      {:ok, %{"success" => true, "version" => version}} ->
        {:ok, version}

      {:ok, %{"error" => reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp deactivate_compiled_mode(tenant_id) do
    SystemTestHelper.deactivate_compiled_mode(tenant_id)
    Process.sleep(100)
    :ok
  end

  defp update_proxy_user_pipeline_version(proxy_user_id, _tenant_id, version) do
    # Update via direct SQL (works from test process since both share the same DB)
    {:ok, uuid_binary} = Ecto.UUID.dump(proxy_user_id)

    case ReactiveProxy.Repo.query(
           "UPDATE proxy_users SET compiled_pipelines_version = $1 WHERE id = $2",
           [version, uuid_binary]
         ) do
      {:ok, %{num_rows: 1}} ->
        Logger.debug("Updated proxy user #{proxy_user_id} compiled_pipelines_version to #{inspect(version)}")

      {:ok, %{num_rows: 0}} ->
        raise "Proxy user #{proxy_user_id} not found for compiled_pipelines_version update"

      {:error, error} ->
        raise "SQL error updating compiled_pipelines_version: #{inspect(error)}"
    end

    # Invalidate auth cache on the proxy server so next request picks up the change
    SystemTestHelper.invalidate_proxy_user_cache_via_api(proxy_user_id)

    # Force the IP cache to refresh on next lookup
    SystemTestHelper.force_refresh_ip_cache_via_api()

    # Small delay to let cache invalidation take effect
    Process.sleep(100)

    :ok
  end

  defp wait_for_pipeline_propagation, do: Process.sleep(200)

  defp test_server_url(path) do
    TestServer.url(path)
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
