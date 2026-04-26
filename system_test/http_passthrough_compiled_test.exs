# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HttpPassthroughCompiledTest do
  @moduledoc """
  System tests for HTTP passthrough behavior when tenant is in COMPILED mode.

  Verifies that HTTP requests to hosts in ignored_hosts are correctly
  passed through without recording, even when the tenant is using
  compiled routing rules.

  Run with: elixir system_test/http_passthrough_compiled_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :byte_faithful_incompatible

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    # Get tenant's original settings before any tests modify them
    tenant = SystemTestHelper.get_system_test_tenant()
    original_settings = SystemTestHelper.get_tenant_settings(tenant.id)

    on_exit(fn ->
      # Ensure we're back in interpreted mode
      deactivate_compiled_mode(tenant.id)

      # Restore original recording settings after all tests
      SystemTestHelper.update_tenant_recording_settings(tenant, %{
        recording_mode: original_settings.recording_mode,
        recorded_hosts: original_settings.recorded_hosts,
        ignored_hosts: original_settings.ignored_hosts
      })
    end)

    {:ok, original_settings: original_settings}
  end

  setup do
    # Start the test server with HTTP (not HTTPS)
    TestServer.start(scheme: :http)

    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    # Ensure we start in interpreted mode for each test
    deactivate_compiled_mode(tenant.id)

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  defp test_url(path) do
    TestServer.url(path)
  end

  defp wait_for_no_exchange(tenant_id, test_id, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 1500)
    # Wait the full timeout to verify no exchange is recorded
    Process.sleep(timeout)

    case SystemTestHelper.wait_for_exchange_by_test_id(tenant_id, test_id, timeout: 100) do
      nil -> :no_exchange_found
      _exchange -> :exchange_found
    end
  end

  # Compile rules and activate compiled mode for tenant
  defp compile_and_activate(tenant_id) do
    case SystemTestHelper.compile_and_activate_rules(tenant_id) do
      {:ok, %{"version" => version}} ->
        Logger.info("Tenant #{tenant_id} is now in compiled mode (version: #{version})")
        {:ok, version}

      {:ok, response} ->
        version = response["version"]
        Logger.info("Tenant #{tenant_id} is now in compiled mode (version: #{version})")
        {:ok, version}

      {:error, reason} ->
        Logger.error("Failed to compile and activate: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp deactivate_compiled_mode(tenant_id) do
    SystemTestHelper.deactivate_compiled_mode(tenant_id)
    # Wait for caches to settle
    Process.sleep(100)
  end

  defp get_evaluation_mode(tenant_id) do
    case SystemTestHelper.get_evaluation_mode_via_api(tenant_id) do
      {:ok, mode} ->
        mode

      {:error, reason} ->
        Logger.error("Failed to get evaluation mode: #{inspect(reason)}")
        nil
    end
  end

  describe "compiled mode passthrough" do
    @tag :compiled_mode_passthrough
    test "HTTP requests to ignored hosts should NOT be recorded in compiled mode", %{
      tenant: tenant
    } do
      test_server_uri = URI.parse(TestServer.url())
      test_server_host = test_server_uri.host

      # Set up record_all mode with TestServer host in ignored list
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: [test_server_host]
        })

      Process.sleep(200)

      # Verify we're in interpreted mode first
      mode_before = get_evaluation_mode(tenant.id)
      assert mode_before == "interpreted"

      # Now put the tenant in compiled mode
      {:ok, version} = compile_and_activate(tenant.id)
      Logger.info("Compiled tenant to version: #{version}")

      mode_after = get_evaluation_mode(tenant.id)
      assert String.starts_with?(mode_after, "compiled")

      # Make HTTP request to ignored host
      TestServer.add("/compiled-mode-ignored-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "should not be recorded") end
      )

      url = test_url("/compiled-mode-ignored-test")
      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200
      assert response.body == "should not be recorded"

      result = wait_for_no_exchange(tenant.id, test_id)

      # Cleanup before assertion
      deactivate_compiled_mode(tenant.id)

      assert result == :no_exchange_found,
             "HTTP request to ignored host was recorded in compiled mode"
    end

    @tag :compiled_mode_passthrough
    test "HTTP POST requests to ignored hosts should NOT be recorded in compiled mode", %{
      tenant: tenant
    } do
      test_server_uri = URI.parse(TestServer.url())
      test_server_host = test_server_uri.host

      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: [test_server_host]
        })

      Process.sleep(200)

      # Put tenant in compiled mode
      {:ok, _version} = compile_and_activate(tenant.id)

      request_body = "test payload for compiled mode POST"

      TestServer.add("/compiled-mode-post-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "received: #{body}")
        end
      )

      url = test_url("/compiled-mode-post-test")

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          method: :post,
          headers: [{"content-type", "text/plain"}],
          body: request_body
        )

      assert response.status == 200
      assert response.body == "received: #{request_body}"

      result = wait_for_no_exchange(tenant.id, test_id)

      # Cleanup before assertion
      deactivate_compiled_mode(tenant.id)

      assert result == :no_exchange_found,
             "HTTP POST to ignored host was recorded in compiled mode"
    end

    @tag :compiled_mode_passthrough
    test "record_selected mode should NOT record HTTP requests to non-selected hosts in compiled mode",
         %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_selected,
          recorded_hosts: ["example.com"]
        })

      Process.sleep(200)

      # Put tenant in compiled mode
      {:ok, _version} = compile_and_activate(tenant.id)

      TestServer.add("/compiled-mode-not-selected-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "not selected") end
      )

      url = test_url("/compiled-mode-not-selected-test")
      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200

      result = wait_for_no_exchange(tenant.id, test_id)

      # Cleanup before assertion
      deactivate_compiled_mode(tenant.id)

      assert result == :no_exchange_found,
             "HTTP request to non-selected host was recorded in compiled mode"
    end
  end

  describe "mode parity" do
    @tag :mode_comparison
    test "both interpreted and compiled modes correctly ignore hosts", %{tenant: tenant} do
      test_server_uri = URI.parse(TestServer.url())
      test_server_host = test_server_uri.host

      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: [test_server_host]
        })

      Process.sleep(200)

      # Test 1: Interpreted mode
      mode = get_evaluation_mode(tenant.id)
      assert mode == "interpreted"

      TestServer.add("/interpreted-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "interpreted") end
      )

      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_url("/interpreted-test"))

      assert response1.status == 200

      result1 = wait_for_no_exchange(tenant.id, test_id1)

      # Test 2: Compiled mode
      {:ok, _version} = compile_and_activate(tenant.id)

      mode2 = get_evaluation_mode(tenant.id)
      assert String.starts_with?(mode2, "compiled")

      TestServer.add("/compiled-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "compiled") end
      )

      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: test_url("/compiled-test"))
      assert response2.status == 200

      result2 = wait_for_no_exchange(tenant.id, test_id2)

      # Cleanup
      deactivate_compiled_mode(tenant.id)

      # Both modes should behave the same
      assert result1 == :no_exchange_found,
             "Interpreted mode should NOT record ignored hosts"

      assert result2 == :no_exchange_found,
             "Compiled mode should NOT record ignored hosts"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
