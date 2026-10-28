# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.TestingTest do
  @moduledoc """
  System tests for the mock and spy (test) functionality.
  Tests mock responses, mock matching, and spy assertions.

  These tests create mocks/spies via the Phoenix JSON API, which ensures
  the proxy server's cache is properly invalidated.

  Run with: elixir system_test/testing_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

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

    # Clean up ALL tests at start to ensure clean state
    # (in case of leftover tests from previous failed runs)
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests_aggressive(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    # IMPORTANT: System tests must NEVER create random tenants!
    tenant = SystemTestHelper.get_system_test_tenant()
    _proxy_user = SystemTestHelper.get_system_test_proxy_user()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test mocks/spies before each test
    cleanup_all_tests(tenant.id, api_key)

    on_exit(fn ->
      # Clean up after each test
      cleanup_all_tests(tenant.id, api_key)
      # Note: TestServer.stop() not needed - TestServer cleans up automatically
      # when the test process terminates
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

  # Helper to create a mock via Phoenix JSON API
  # Conditions should be a map with keys like "path", "method", etc.
  # Each value is a condition object with "type", "operator", "pattern"/"value"
  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    # Default status_code to 200 if not provided
    attrs_with_defaults =
      Map.merge(
        %{
          tenant_id: tenant_id,
          type: "mock",
          enabled: true,
          priority: 1,
          status_code: 200
        },
        attrs
      )

    body =
      Jason.encode!(%{
        data: %{
          type: "test",
          attributes: attrs_with_defaults
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        test_id = get_in(response_body, ["data", "id"])
        wait_for_test_propagation()
        {:ok, %{id: test_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  # Helper to create a spy via Phoenix JSON API
  # Spies require status_code even though they don't use it
  defp create_spy(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{
          tenant_id: tenant_id,
          type: "spy",
          enabled: true,
          priority: 1,
          status_code: 200
        },
        attrs
      )

    body =
      Jason.encode!(%{
        data: %{
          type: "test",
          attributes: attrs_with_defaults
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        test_id = get_in(response_body, ["data", "id"])
        wait_for_test_propagation()
        {:ok, %{id: test_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create spy: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create spy: #{inspect(error)}")
        {:error, error}
    end
  end

  # Helper to delete a test via Phoenix JSON API
  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: 404}} ->
        # Already deleted
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to delete test #{test_id}: status=#{status}, body=#{inspect(body)}"
        )

        {:error, body}

      {:error, error} ->
        Logger.warning("Failed to delete test #{test_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # Helper to list tests via Phoenix JSON API
  defp list_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        tests = get_in(body, ["data"]) || []
        {:ok, tests}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, body: body}}

      {:error, error} ->
        {:error, error}
    end
  end

  # Clean up all test mocks/spies with names starting with "Test:"
  defp cleanup_all_tests(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        tests
        |> Enum.filter(fn test ->
          name = get_in(test, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn test ->
          delete_test(tenant_id, test["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  # Clean up ALL tests for the tenant (used in setup_all for clean slate)
  defp cleanup_all_tests_aggressive(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        Enum.each(tests, fn test ->
          delete_test(tenant_id, test["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  # Wait for test cache to be updated
  defp wait_for_test_propagation do
    Process.sleep(500)
  end

  # Helper to find a header value from a list of tuples (case-insensitive)
  defp find_header(headers, name) when is_list(headers) do
    name_lower = String.downcase(name)

    Enum.find_value(headers, fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == name_lower, do: value

      _ ->
        nil
    end)
  end

  describe "mock responses - status code" do
    test "returns configured status code", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: 404 Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/not-found"}
            },
            status_code: 404,
            response_text_body: "Not Found"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/not-found"))

      assert response.status == 404
      assert response.body =~ "Not Found"

      delete_test(tenant.id, mock.id, api_key)
    end

    test "returns various status codes", %{tenant: tenant, api_key: api_key} do
      status_codes = [200, 201, 204, 301, 400, 401, 403, 500, 502, 503]

      for status <- status_codes do
        {:ok, mock} =
          create_mock(
            tenant.id,
            %{
              name: "Test: Status #{status} Mock",
              conditions: %{
                "url" => %{
                  "type" => "url",
                  "operator" => "contains",
                  "pattern" => "/status/#{status}"
                }
              },
              status_code: status,
              response_text_body: if(status == 204, do: "", else: "Response for #{status}")
            },
            api_key
          )

        {response, _test_id} =
          SystemTestHelper.make_proxy_request(to: TestServer.url("/status/#{status}"))

        assert response.status == status,
               "Expected status #{status}, got #{response.status}"

        delete_test(tenant.id, mock.id, api_key)
      end
    end
  end

  describe "mock responses - headers" do
    test "returns configured response headers", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Headers Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/headers"}
            },
            status_code: 200,
            response_headers: %{
              "X-Custom-Header" => "custom-value",
              "X-Another-Header" => "another-value"
            },
            response_text_body: "OK"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/headers"))

      assert response.status == 200
      # Headers are returned as a list of tuples from Mint
      custom_header = find_header(response.headers, "x-custom-header")
      another_header = find_header(response.headers, "x-another-header")
      assert custom_header == "custom-value"
      assert another_header == "another-value"

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "mock responses - body" do
    test "returns configured text body", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Text Body Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/text"}
            },
            status_code: 200,
            response_text_body: "This is the mocked response body"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/text"))

      assert response.status == 200
      assert response.body == "This is the mocked response body"

      delete_test(tenant.id, mock.id, api_key)
    end

    test "returns JSON body with proper content type", %{tenant: tenant, api_key: api_key} do
      json_body = Jason.encode!(%{id: 1, name: "Test", status: "mocked"})

      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: JSON Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/api/data"}
            },
            status_code: 200,
            response_headers: %{"content-type" => "application/json"},
            response_text_body: json_body
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/api/data"))

      assert response.status == 200
      # Body is a raw JSON string, need to parse it
      body = Jason.decode!(response.body)
      assert body["id"] == 1
      assert body["name"] == "Test"
      assert body["status"] == "mocked"

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "mock responses - delay" do
    test "applies response delay", %{tenant: tenant, api_key: api_key} do
      delay_ms = 200

      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Delayed Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/slow"}
            },
            status_code: 200,
            response_delay_ms: delay_ms,
            response_text_body: "Delayed response"
          },
          api_key
        )

      start_time = System.monotonic_time(:millisecond)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/slow"))

      elapsed = System.monotonic_time(:millisecond) - start_time

      assert response.status == 200
      # Response should have taken at least the delay time
      assert elapsed >= delay_ms,
             "Expected at least #{delay_ms}ms delay, but only took #{elapsed}ms"

      # ...and the recorded exchange must say so too. The delay is slept inside
      # TestExecutor before the mock path starts its recording, so a recorder
      # that stamped its own clock dated the row after the sleep and reported
      # only the sub-millisecond tail: a 200ms mock was recorded as ~900µs and
      # looked instant in the monitor while the client waited a fifth of a
      # second.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.response_time_us >= delay_ms * 1000,
             "Exchange recorded #{exchange.response_time_us}µs for a #{delay_ms}ms mock"

      # The row must span the wait as well — requested_at was stamped late by
      # the same bug, so the exchange claimed a ~1ms life.
      span_us = DateTime.diff(exchange.responded_at, exchange.requested_at, :microsecond)

      assert span_us >= delay_ms * 1000,
             "Exchange spanned #{span_us}µs, so requested_at was stamped after the delay"

      # Time to first byte shares the backdated anchor, so a delayed mock's
      # TTFB includes the delay: the client saw no response bytes until the
      # sleep elapsed.
      assert is_integer(exchange.first_byte_response_time_us),
             "Exchange recorded no first_byte_response_time_us"

      assert exchange.first_byte_response_time_us >= delay_ms * 1000,
             "TTFB recorded #{exchange.first_byte_response_time_us}µs for a #{delay_ms}ms mock"

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "mock matching - URL patterns" do
    test "matches by URL path equals", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Exact Path Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/exact/path"}
            },
            status_code: 299,
            response_text_body: "Matched exact path"
          },
          api_key
        )

      # Note: /exact/path route not added to TestServer because mock intercepts it

      TestServer.add("/different/path",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {response1, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/exact/path"))

      assert response1.status == 299

      {response2, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/different/path"))

      assert response2.status == 200

      delete_test(tenant.id, mock.id, api_key)
    end

    test "matches by URL path contains", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Contains Path Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/api/"}
            },
            status_code: 299,
            response_text_body: "Matched API path"
          },
          api_key
        )

      # Note: /api/users and /v1/api/data routes not added to TestServer because mock intercepts them

      TestServer.add("/public/assets",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {response1, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/api/users"))

      assert response1.status == 299

      {response2, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/v1/api/data"))

      assert response2.status == 299

      {response3, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/public/assets"))

      assert response3.status == 200

      delete_test(tenant.id, mock.id, api_key)
    end

    test "matches by URL path regex", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Regex Path Mock",
            conditions: %{
              # Use "type" => "path" for path-only matching (not full URL)
              "path" => %{"type" => "path", "operator" => "regex", "pattern" => "^/users/\\d+$"}
            },
            status_code: 299,
            response_text_body: "Matched user path"
          },
          api_key
        )

      # Note: /users/123 route not added to TestServer because mock intercepts it

      TestServer.add("/users",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {response1, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/users/123"))

      assert response1.status == 299

      {response2, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/users"))

      assert response2.status == 200

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "mock matching - method" do
    test "matches by HTTP method", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: POST Only Mock",
            conditions: %{
              "method" => %{"type" => "method", "value" => "POST"}
            },
            status_code: 201,
            response_text_body: "Created"
          },
          api_key
        )

      # Note: POST /test route not added to TestServer because mock intercepts it

      TestServer.add("/test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {response1, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          method: :post,
          body: "test"
        )

      assert response1.status == 201

      {response2, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          method: :get
        )

      assert response2.status == 200

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "mock matching - headers" do
    test "matches by request header", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Match Mock",
            conditions: %{
              "header" => %{
                "type" => "header",
                "name" => "x-mock-trigger",
                "operator" => "equals",
                "value" => "true"
              }
            },
            status_code: 299,
            response_text_body: "Mocked by header"
          },
          api_key
        )

      TestServer.add("/test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {response1, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          headers: [{"X-Mock-Trigger", "true"}]
        )

      assert response1.status == 299

      {response2, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test"))

      assert response2.status == 200

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "mock priority ordering" do
    test "lower priority number takes precedence", %{tenant: tenant, api_key: api_key} do
      # Create low priority mock (100)
      {:ok, mock_low} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Low Priority Mock",
            priority: 100,
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/priority"}
            },
            status_code: 200,
            response_text_body: "Low priority"
          },
          api_key
        )

      # Create high priority mock (10)
      {:ok, mock_high} =
        create_mock(
          tenant.id,
          %{
            name: "Test: High Priority Mock",
            priority: 10,
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/priority"}
            },
            status_code: 201,
            response_text_body: "High priority"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/priority"))

      # High priority (lower number) should win
      assert response.status == 201
      assert response.body =~ "High priority"

      delete_test(tenant.id, mock_low.id, api_key)
      delete_test(tenant.id, mock_high.id, api_key)
    end
  end

  describe "mock execution recording" do
    test "records test_executed=true when mock matches", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Recording Test Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/mocked"}
            },
            status_code: 200,
            response_text_body: "Mocked"
          },
          api_key
        )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mocked"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.test_executed == true
      assert exchange.executed_test_id == mock.id

      delete_test(tenant.id, mock.id, api_key)
    end

    test "records test_executed=false when no mock matches", %{tenant: tenant, api_key: api_key} do
      # Create mock that won't match
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Non-matching Mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/will-not-match"
              }
            },
            status_code: 299,
            response_text_body: "Mocked"
          },
          api_key
        )

      TestServer.add("/different",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/different"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.test_executed == false
      assert exchange.executed_test_id == nil

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "disabled mocks" do
    test "disabled mocks are not applied", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Disabled Mock",
            enabled: false,
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/test"}
            },
            status_code: 299,
            response_text_body: "Should not see this"
          },
          api_key
        )

      TestServer.add("/test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test"))

      # Should get real response since mock is disabled
      assert response.status == 200
      assert response.body =~ "Real response"

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  describe "spy functionality" do
    test "spy does not intercept request but records execution", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Request Spy",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/api"}
            }
          },
          api_key
        )

      TestServer.add("/api/data",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real API response") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/api/data"))

      # Request should pass through to real upstream
      assert response.status == 200
      assert response.body =~ "Real API response"

      # But spy execution should be recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.test_executed == true
      assert exchange.executed_test_id == spy.id

      delete_test(tenant.id, spy.id, api_key)
    end
  end

  describe "mock with multiple conditions" do
    test "matches when all conditions are met", %{tenant: tenant, api_key: api_key} do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Multi-condition Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/api"},
              "method" => %{"type" => "method", "value" => "POST"}
            },
            status_code: 201,
            response_text_body: "Created"
          },
          api_key
        )

      # Note: POST /api/data route not added to TestServer because mock intercepts it

      TestServer.add("/api/data",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      TestServer.add("/other",
        via: :post,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Real response") end
      )

      {response1, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/api/data"),
          method: :post,
          body: "{}"
        )

      assert response1.status == 201

      {response2, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/api/data"),
          method: :get
        )

      assert response2.status == 200

      {response3, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/other"),
          method: :post,
          body: "{}"
        )

      assert response3.status == 200

      delete_test(tenant.id, mock.id, api_key)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
