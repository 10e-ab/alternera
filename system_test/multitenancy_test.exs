# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.MultitenancyTest do
  @moduledoc """
  System tests for multi-tenant isolation.

  Tests verify that:
  - HTTP exchanges are isolated between tenants
  - Proxy users are isolated between tenants
  - Routing rules only apply to their tenant
  - Mocks/tests only apply to their tenant
  - Settings changes in one tenant don't affect others
  - Concurrent requests from multiple tenants are handled correctly

  Prerequisites:
  - Proxy server running on port 8888
  - Two system test tenants configured:
    - 127.0.0.3 - System Test (primary)
    - 127.0.0.5 - System Test 2 (secondary)
  - Loopback aliases: sudo ifconfig lo0 alias 127.0.0.3 up && sudo ifconfig lo0 alias 127.0.0.5 up

  Run with: elixir system_test/multitenancy_test.exs
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :requires_loopback_aliases
  # Subject is IP-based tenant attribution (multi-loopback binds) — ip-auth-only (FR-053)
  @moduletag :requires_ip_auth

  alias ReactiveProxy.Proxy.{Authenticator, HttpExchange}
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    # Start the resource tracker (handle already started)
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

    # Initialize authenticator cache
    Authenticator.init_cache()

    # Get API key for tenant 1 (used for rule/mock creation)
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test rules/mocks
    tenant1 = SystemTestHelper.get_system_test_tenant()
    _tenant2 = SystemTestHelper.get_system_test_tenant_2()

    cleanup_test_rules(tenant1.id, api_key)
    cleanup_test_mocks(tenant1.id, api_key)

    on_exit(fn ->
      cleanup_test_rules(tenant1.id, api_key)
      cleanup_test_mocks(tenant1.id, api_key)
    end)

    %{api_key: api_key}
  end

  setup context do
    {:ok, _pid} = TestServer.start()

    # Use both pre-configured system test tenants
    tenant1 = SystemTestHelper.get_system_test_tenant()
    tenant2 = SystemTestHelper.get_system_test_tenant_2()
    proxy_user1 = SystemTestHelper.get_system_test_proxy_user()
    proxy_user2 = SystemTestHelper.get_system_test_proxy_user_2()

    api_key = context[:api_key]

    %{
      tenant1: tenant1,
      tenant2: tenant2,
      proxy_user1: proxy_user1,
      proxy_user2: proxy_user2,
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

  # Helper to create a rule via Phoenix JSON API
  defp create_rule(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    attrs_with_tenant = Map.put(attrs, :tenant_id, tenant_id)

    body =
      Jason.encode!(%{
        data: %{
          type: "routing_rule",
          attributes: attrs_with_tenant
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        rule_id = get_in(response_body, ["data", "id"])
        {:ok, %{id: rule_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create rule: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        {:error, error}
    end
  end

  # Helper to delete a rule
  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      _ -> :ok
    end
  end

  # Helper to list rules
  defp list_rules(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, get_in(body, ["data"]) || []}

      _ ->
        {:ok, []}
    end
  end

  # Helper to create a mock via Phoenix JSON API
  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_tenant =
      attrs
      |> Map.put(:tenant_id, tenant_id)
      |> Map.put(:type, "mock")

    body =
      Jason.encode!(%{
        data: %{
          type: "test",
          attributes: attrs_with_tenant
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        mock_id = get_in(response_body, ["data", "id"])
        {:ok, %{id: mock_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        {:error, error}
    end
  end

  # Helper to delete a mock
  defp delete_mock(tenant_id, mock_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{mock_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      _ -> :ok
    end
  end

  # Helper to list mocks
  defp list_mocks(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, get_in(body, ["data"]) || []}

      _ ->
        {:ok, []}
    end
  end

  # Cleanup helper for test rules
  defp cleanup_test_rules(tenant_id, api_key) do
    case list_rules(tenant_id, api_key) do
      {:ok, rules} ->
        rules
        |> Enum.filter(fn rule ->
          name = get_in(rule, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn rule ->
          delete_rule(tenant_id, rule["id"], api_key)
        end)

      _ ->
        :ok
    end
  end

  # Cleanup helper for test mocks
  defp cleanup_test_mocks(tenant_id, api_key) do
    case list_mocks(tenant_id, api_key) do
      {:ok, mocks} ->
        mocks
        |> Enum.filter(fn mock ->
          name = get_in(mock, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn mock ->
          delete_mock(tenant_id, mock["id"], api_key)
        end)

      _ ->
        :ok
    end
  end

  defp wait_for_propagation do
    Process.sleep(500)
  end

  describe "Tenant data isolation" do
    test "exchanges are isolated between tenants", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      TestServer.add("/tenant1-request",
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      TestServer.add("/tenant2-request",
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      # Make request from tenant 1's IP
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/tenant1-request"),
          from_ip: {127, 0, 0, 3}
        )

      assert response1.status == 200

      # Make request from tenant 2's IP
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/tenant2-request"),
          from_ip: {127, 0, 0, 5}
        )

      assert response2.status == 200

      # Wait for exchanges to be recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)

      # Verify exchanges are isolated
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"
      assert exchange1.tenant_id == tenant1.id
      assert exchange2.tenant_id == tenant2.id
      assert exchange1.tenant_id != exchange2.tenant_id

      # Verify tenant 1 can't see tenant 2's exchange
      tenant1_exchanges = SystemTestHelper.get_tenant_exchanges(tenant1.id)

      tenant1_test_ids =
        Enum.map(tenant1_exchanges, fn ex ->
          Map.get(ex.request_headers || %{}, "x-test-request-id")
        end)

      refute test_id2 in tenant1_test_ids

      # Verify tenant 2 can't see tenant 1's exchange
      tenant2_exchanges = SystemTestHelper.get_tenant_exchanges(tenant2.id)

      tenant2_test_ids =
        Enum.map(tenant2_exchanges, fn ex ->
          Map.get(ex.request_headers || %{}, "x-test-request-id")
        end)

      refute test_id1 in tenant2_test_ids
    end

    test "proxy users are associated with correct tenant", %{
      tenant1: tenant1,
      tenant2: tenant2,
      proxy_user1: proxy_user1,
      proxy_user2: proxy_user2
    } do
      # Add route twice for two requests
      for _ <- 1..2 do
        TestServer.add("/test",
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Request from tenant 1
      {_, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 3}
        )

      # Request from tenant 2
      {_, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 5}
        )

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)

      # Verify exchange recording
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Verify proxy users are correct
      assert exchange1.proxy_user_id == proxy_user1.id
      assert exchange2.proxy_user_id == proxy_user2.id
      assert proxy_user1.tenant_id == tenant1.id
      assert proxy_user2.tenant_id == tenant2.id
    end
  end

  describe "Routing rules isolation" do
    test "routing rules only apply to their tenant", %{
      tenant1: tenant1,
      tenant2: tenant2,
      api_key: api_key
    } do
      # Create a rule that only applies to tenant 1
      {:ok, rule} =
        create_rule(
          tenant1.id,
          %{
            name: "Test: Tenant 1 Only Rule",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Tenant1-Rule" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_propagation()

      # Add route twice for two requests
      for _ <- 1..2 do
        TestServer.add("/test",
          to: fn conn ->
            tenant1_header = Plug.Conn.get_req_header(conn, "x-tenant1-rule")

            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(
              200,
              Jason.encode!(%{"rule_applied" => List.first(tenant1_header)})
            )
          end
        )
      end

      # Request from tenant 1 - rule should apply
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 3}
        )

      body1 = Jason.decode!(response1.body)
      assert body1["rule_applied"] == "applied"

      # Request from tenant 2 - rule should NOT apply
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 5}
        )

      body2 = Jason.decode!(response2.body)
      assert body2["rule_applied"] == nil

      # Validate exchanges were recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Cleanup
      delete_rule(tenant1.id, rule.id, api_key)
    end
  end

  describe "Mock/test isolation" do
    test "mocks only apply to their tenant", %{
      tenant1: tenant1,
      tenant2: tenant2,
      api_key: api_key
    } do
      # Create a mock that only applies to tenant 1
      # The mock will match requests to a specific path and return a custom response
      {:ok, mock} =
        create_mock(
          tenant1.id,
          %{
            name: "Test: Tenant 1 Mock",
            enabled: true,
            status_code: 201,
            response_text_body: "Mocked by tenant 1",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/mock-test"}
            }
          },
          api_key
        )

      wait_for_propagation()

      # Add route once - mock intercepts tenant1's request, only tenant2 hits TestServer
      TestServer.add("/mock-test",
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Real server response")
        end
      )

      # Request from tenant 1 to a mocked path - should get mocked response
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/mock-test"),
          from_ip: {127, 0, 0, 3}
        )

      # Should get mocked response (201 with custom body)
      assert response1.status == 201
      assert response1.body == "Mocked by tenant 1"

      # Request from tenant 2 to the same path - should get real response
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/mock-test"),
          from_ip: {127, 0, 0, 5}
        )

      # Should get real server response (200)
      assert response2.status == 200
      assert response2.body == "Real server response"

      # Validate exchanges were recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 201
      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Cleanup
      delete_mock(tenant1.id, mock.id, api_key)
    end
  end

  describe "Concurrent multi-tenant operations" do
    test "handles concurrent requests from multiple tenants", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      # Add route 10 times for 10 concurrent requests (5 from each tenant)
      for _ <- 1..10 do
        TestServer.add("/concurrent",
          to: fn conn ->
            Process.sleep(5)
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Capture URL before spawning tasks (TestServer instance is process-local)
      test_url = TestServer.url("/concurrent")

      # Make concurrent requests from both tenants
      tasks =
        for _ <- 1..5 do
          [
            Task.async(fn ->
              {response, test_id} =
                SystemTestHelper.make_proxy_request(
                  to: test_url,
                  from_ip: {127, 0, 0, 3}
                )

              {:tenant1, response.status, test_id}
            end),
            Task.async(fn ->
              {response, test_id} =
                SystemTestHelper.make_proxy_request(
                  to: test_url,
                  from_ip: {127, 0, 0, 5}
                )

              {:tenant2, response.status, test_id}
            end)
          ]
        end
        |> List.flatten()

      results = Task.await_many(tasks, 30_000)

      # All requests should succeed
      for {_tenant, status, _test_id} <- results do
        assert status == 200
      end

      # Wait for exchanges to be recorded
      Process.sleep(500)

      # Verify exchanges were recorded to correct tenants
      tenant1_results = Enum.filter(results, fn {t, _, _} -> t == :tenant1 end)
      tenant2_results = Enum.filter(results, fn {t, _, _} -> t == :tenant2 end)

      for {:tenant1, _, test_id} <- tenant1_results do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
        assert exchange.tenant_id == tenant1.id
      end

      for {:tenant2, _, test_id} <- tenant2_results do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
        assert exchange.tenant_id == tenant2.id
      end
    end
  end

  describe "Settings isolation" do
    test "redaction settings are isolated between tenants", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      # Enable redaction for tenant 1 only
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant1, %{
          redaction_enabled: true,
          redact_headers: ["x-secret-header"]
        })

      # Ensure tenant 2 has redaction disabled
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant2, %{
          redaction_enabled: false,
          redact_headers: []
        })

      Process.sleep(300)

      # Add route twice for two requests
      for _ <- 1..2 do
        TestServer.add("/test",
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Request from tenant 1 with secret header - should be redacted
      {_, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 3},
          headers: [{"X-Secret-Header", "secret-value-1"}]
        )

      # Request from tenant 2 with same header - should NOT be redacted
      {_, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          from_ip: {127, 0, 0, 5},
          headers: [{"X-Secret-Header", "secret-value-2"}]
        )

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)

      # Verify exchange recording
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Tenant 1's header should be redacted
      assert exchange1.request_headers["x-secret-header"] == "[REDACTED]"

      # Tenant 2's header should NOT be redacted
      assert exchange2.request_headers["x-secret-header"] == "secret-value-2"

      # Cleanup - restore default settings
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant1, %{
          redaction_enabled: false,
          redact_headers: []
        })
    end
  end

  describe "Tenant identification" do
    test "exchanges correctly identify source tenant", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      # Add each route twice (once per tenant)
      for _ <- 1..2 do
        TestServer.add("/tenant-id-test-1",
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      for _ <- 1..2 do
        TestServer.add("/tenant-id-test-2",
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      for _ <- 1..2 do
        TestServer.add("/tenant-id-test-3",
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Multiple requests from different tenants
      requests =
        for {ip, tenant} <- [{{127, 0, 0, 3}, tenant1}, {{127, 0, 0, 5}, tenant2}],
            i <- 1..3 do
          {response, test_id} =
            SystemTestHelper.make_proxy_request(
              to: TestServer.url("/tenant-id-test-#{i}"),
              from_ip: ip
            )

          {response.status, test_id, tenant}
        end

      # Wait for all exchanges to be recorded
      Process.sleep(500)

      # Verify each exchange is correctly attributed to its tenant
      for {status, test_id, expected_tenant} <- requests do
        assert status == 200

        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(expected_tenant.id, test_id)

        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
        assert exchange.tenant_id == expected_tenant.id
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
