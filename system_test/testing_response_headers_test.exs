# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.TestingResponseHeadersTest do
  @moduledoc """
  System tests verifying that mock and spy test metadata headers
  (alternera-proxy-test-*) are returned to the client in the HTTP response.

  These headers allow clients to programmatically detect whether a mock
  or spy was executed, which test matched, and (for spies) assertion results.

  Run with: ./system_test/run_system_test.sh system_test/testing_response_headers_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    on_exit(fn ->
      cleanup_all_tests(tenant.id, api_key)
    end)

    %{tenant: tenant, api_key: api_key}
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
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

  defp create_spy(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "spy", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body =
      Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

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

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      _ -> :ok
    end
  end

  defp list_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} -> {:ok, get_in(body, ["data"]) || []}
      {:ok, %{status: status, body: body}} -> {:error, %{status: status, body: body}}
      {:error, error} -> {:error, error}
    end
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        tests
        |> Enum.filter(fn test ->
          name = get_in(test, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn test -> delete_test(tenant_id, test["id"], api_key) end)

      {:error, _} ->
        :ok
    end
  end

  defp wait_for_test_propagation, do: Process.sleep(500)

  defp find_header(headers, name) when is_list(headers) do
    name_lower = String.downcase(name)

    Enum.find_value(headers, fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == name_lower, do: value

      _ ->
        nil
    end)
  end

  # ── Mock response header tests ──────────────────────────────────────

  describe "mock response metadata headers" do
    test "mock response includes alternera-proxy-test-executed header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Executed Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/mock-hdr-exec"}
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-exec"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock response includes test type header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Type Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/mock-hdr-type"}
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-type"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-type") == "mock"

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock response includes test ID header matching the mock", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header ID Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/mock-hdr-id"}
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-id"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-id") == mock.id

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock with a passing request assertion reports success in the result header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Result Mock Success",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/mock-hdr-result-ok"
              }
            },
            # Mock assertions are *request* assertions, keyed under "request".
            assertions: %{
              "request" => %{
                "enabled" => true,
                "combinator" => "and",
                "not" => false,
                "groups" => [],
                "assertions" => [
                  %{
                    "id" => "assertion-1",
                    "type" => "request_method",
                    "operator" => "equals",
                    "value" => "GET",
                    "enabled" => true
                  }
                ]
              }
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-result-ok"))

      assert response.status == 200
      # Same header name the spy paths emit, so one read covers both types.
      assert find_header(response.headers, "alternera-proxy-test-result") == "success"

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock with a failing request assertion reports failure in the result header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Result Mock Failure",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/mock-hdr-result-fail"
              }
            },
            assertions: %{
              "request" => %{
                "enabled" => true,
                "combinator" => "and",
                "not" => false,
                "groups" => [],
                "assertions" => [
                  %{
                    "id" => "assertion-1",
                    "type" => "request_method",
                    "operator" => "equals",
                    "value" => "POST",
                    "enabled" => true
                  }
                ]
              }
            },
            response_text_body: "mocked"
          },
          api_key
        )

      # A GET against a mock asserting POST: the mock response is still served,
      # the assertion result is reported in the header.
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-result-fail"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock without assertions omits the result header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Result Mock None",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/mock-hdr-result-none"
              }
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-result-none"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      # No assertions evaluated → nothing to report, so consumers counting
      # success/failure will legitimately see fewer than "matched".
      assert find_header(response.headers, "alternera-proxy-test-result") == nil

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock response includes test name header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Name Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/mock-hdr-name"}
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-name"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-name") == "Test: Header Name Mock"

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock response includes executed-at timestamp header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Header Timestamp Mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/mock-hdr-time"
              }
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-time"))

      assert response.status == 200
      executed_at = find_header(response.headers, "alternera-proxy-test-executed-at")
      assert executed_at != nil, "Expected Alternera-Proxy-Test-Executed-At header"
      # Should be a valid ISO 8601 timestamp
      assert executed_at =~ ~r/^\d{4}-\d{2}-\d{2}/

      delete_test(tenant.id, mock.id, api_key)
    end

    test "mock custom response headers coexist with test metadata headers", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Custom + Meta Headers Mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/mock-hdr-both"
              }
            },
            status_code: 200,
            response_headers: %{
              "X-Custom-Header" => "custom-value"
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-hdr-both"))

      assert response.status == 200
      # Custom headers should be present
      assert find_header(response.headers, "x-custom-header") == "custom-value"
      # Test metadata headers should also be present
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-type") == "mock"
      assert find_header(response.headers, "alternera-proxy-test-id") == mock.id

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  # ── Spy response header tests ───────────────────────────────────────

  describe "spy response metadata headers" do
    test "spy response includes alternera-proxy-test-executed header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Header Executed Spy",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/spy-hdr-exec"}
            }
          },
          api_key
        )

      TestServer.add("/spy-hdr-exec",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "upstream response") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-hdr-exec"))

      assert response.status == 200
      assert response.body =~ "upstream response"
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"

      delete_test(tenant.id, spy.id, api_key)
    end

    test "spy response includes test type header as spy", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Header Type Spy",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/spy-hdr-type"}
            }
          },
          api_key
        )

      TestServer.add("/spy-hdr-type",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "upstream") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-hdr-type"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-type") == "spy"

      delete_test(tenant.id, spy.id, api_key)
    end

    test "spy response includes test ID header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Header ID Spy",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/spy-hdr-id"}
            }
          },
          api_key
        )

      TestServer.add("/spy-hdr-id",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "upstream") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-hdr-id"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-id") == spy.id

      delete_test(tenant.id, spy.id, api_key)
    end

    test "spy response includes test result header (success when no assertions)", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Header Result Spy",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/spy-hdr-result"
              }
            }
          },
          api_key
        )

      TestServer.add("/spy-hdr-result",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "upstream") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-hdr-result"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-result") == "success"

      delete_test(tenant.id, spy.id, api_key)
    end

    test "spy with failing assertion includes failure reason header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Header Failure Spy",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/spy-hdr-fail"
              }
            },
            assertions: %{
              "enabled" => true,
              "combinator" => "and",
              "not" => false,
              "groups" => [],
              "assertions" => [
                %{
                  "id" => "assertion-1",
                  "type" => "response_body",
                  "operator" => "equals",
                  "value" => "this will not match",
                  "enabled" => true
                }
              ]
            }
          },
          api_key
        )

      TestServer.add("/spy-hdr-fail",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "actual upstream response") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-hdr-fail"))

      assert response.status == 200
      # Upstream response should pass through
      assert response.body =~ "actual upstream response"
      # Spy headers should indicate failure
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"
      # Failure reason header should be present
      failure_reason = find_header(response.headers, "alternera-proxy-test-failure-reason")
      assert failure_reason != nil, "Expected failure reason header"

      delete_test(tenant.id, spy.id, api_key)
    end

    test "spy with passing assertion includes success result header", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Header Success Spy",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/spy-hdr-pass"
              }
            },
            assertions: %{
              "enabled" => true,
              "combinator" => "and",
              "not" => false,
              "groups" => [],
              "assertions" => [
                %{
                  "id" => "assertion-1",
                  "type" => "status_code",
                  "operator" => "equals",
                  "value" => "200",
                  "enabled" => true
                }
              ]
            }
          },
          api_key
        )

      TestServer.add("/spy-hdr-pass",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-hdr-pass"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-result") == "success"
      # No failure reason header when assertions pass
      assert find_header(response.headers, "alternera-proxy-test-failure-reason") == nil

      delete_test(tenant.id, spy.id, api_key)
    end

    test "spy preserves upstream response headers alongside test metadata", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Upstream Headers Spy",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/spy-hdr-upstream"
              }
            }
          },
          api_key
        )

      TestServer.add("/spy-hdr-upstream",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-upstream-custom", "upstream-value")
          |> Plug.Conn.send_resp(200, "upstream")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-hdr-upstream"))

      assert response.status == 200
      # Upstream custom header should be preserved
      assert find_header(response.headers, "x-upstream-custom") == "upstream-value"
      # Spy metadata headers should also be present
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-type") == "spy"

      delete_test(tenant.id, spy.id, api_key)
    end
  end

  # ── Exchange recording tests ────────────────────────────────────────

  describe "exchange recording with test metadata" do
    test "mock execution is recorded in exchange", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: Recorded Mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/mock-recorded"
              }
            },
            response_text_body: "mocked"
          },
          api_key
        )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/mock-recorded"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil, "Exchange should be recorded"
      assert exchange.test_executed == true
      assert exchange.executed_test_id == mock.id

      delete_test(tenant.id, mock.id, api_key)
    end

    test "spy execution is recorded in exchange", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, spy} =
        create_spy(
          tenant.id,
          %{
            name: "Test: Recorded Spy",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/spy-recorded"
              }
            }
          },
          api_key
        )

      TestServer.add("/spy-recorded",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "upstream") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/spy-recorded"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil, "Exchange should be recorded"
      assert exchange.test_executed == true
      assert exchange.executed_test_id == spy.id

      delete_test(tenant.id, spy.id, api_key)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.at_exit(fn _ -> if failures > 0, do: exit({:shutdown, 1}) end)
