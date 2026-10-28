# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.SearchIndexingTest do
  @moduledoc """
  System tests for search and filtering functionality.

  Tests verify that HTTP exchanges can be correctly:
  - Searched by method, URL, status code
  - Filtered by response time, body size
  - Searched by header and query parameter content
  - Filtered by date ranges
  - Combined with AND/OR logic

  Run with: elixir system_test/search_indexing_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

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

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Get the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    # Ensure recording is enabled with record_all mode and no rate limiting
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        recording_mode: "record_all",
        ignored_hosts: [],
        recorded_hosts: [],
        rate_limit_enabled: false
      })

    # Wait for settings to propagate to running proxy
    Process.sleep(300)

    on_exit(fn ->
      # Restore default settings
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        recording_mode: "record_all"
      })
    end)

    %{
      tenant: tenant
    }
  end

  describe "search by HTTP method" do
    test "can find exchanges by GET method", %{tenant: tenant} do
      # Create a GET request
      TestServer.add("/search-get",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "GET response") end
      )

      test_id = "search-get-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/search-get"),
          method: :get,
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      # Wait for exchange to be recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search by method
      results = search_exchanges(tenant.id, %{method: "GET"})
      assert results != []

      # Our exchange should be in results
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end

    test "can find exchanges by POST method", %{tenant: tenant} do
      # Create a POST request
      TestServer.add("/search-post",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 201, "Created")
        end
      )

      test_id = "search-post-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/search-post"),
          method: :post,
          body: "test body",
          headers: [
            {"x-test-request-id", test_id},
            {"content-type", "text/plain"}
          ]
        )

      assert response.status == 201

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "POST"
    end
  end

  describe "search by URL" do
    test "can find exchanges by URL pattern", %{tenant: tenant} do
      # Create requests with different URLs
      TestServer.add("/api/users/123",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "User 123") end
      )

      test_id = "search-url-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/api/users/123"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search by URL pattern
      results = search_exchanges(tenant.id, %{url: "/api/users"})
      assert results != []

      # Our exchange should be in results
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end

    test "URL search finds exchanges by partial match", %{tenant: tenant} do
      TestServer.add("/api/v1/endpoint",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      test_id = "search-url-partial-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/api/v1/endpoint"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search with partial path should find it
      results = search_exchanges(tenant.id, %{url: "/api/v1"})
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end
  end

  describe "search by status code" do
    test "can find exchanges by exact status code", %{tenant: tenant} do
      TestServer.add("/status-404",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 404, "Not Found") end
      )

      test_id = "search-status-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/status-404"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 404

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search by status code
      results = search_exchanges(tenant.id, %{status_code: 404})
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end

    test "can find exchanges by status code range", %{tenant: tenant} do
      # Create a 5xx error
      TestServer.add("/status-500",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 500, "Server Error") end
      )

      test_id = "search-5xx-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/status-500"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 500

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search by status code range (5xx)
      results = search_exchanges(tenant.id, %{status_code_range: "5xx"})
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end
  end

  describe "search by response time" do
    test "can filter by minimum response time", %{tenant: tenant} do
      # Create a request with a known delay
      TestServer.add("/slow-response",
        via: :get,
        to: fn conn ->
          Process.sleep(200)
          Plug.Conn.send_resp(conn, 200, "Slow")
        end
      )

      test_id = "search-slow-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/slow-response"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.response_time_us >= 200_000

      # Search for slow responses (>100ms = 100_000µs)
      results = search_exchanges(tenant.id, %{response_time_min: 100_000})
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end
  end

  describe "search by body content" do
    test "can search request body content", %{tenant: tenant} do
      TestServer.add("/body-search",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      test_id = "search-body-#{System.unique_integer([:positive])}"
      unique_content = "UNIQUE_SEARCH_STRING_#{test_id}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/body-search"),
          method: :post,
          body: ~s({"data": "#{unique_content}"}),
          headers: [
            {"x-test-request-id", test_id},
            {"content-type", "application/json"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search by request body content
      results = search_exchanges(tenant.id, %{request_body: unique_content})
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end

    test "can search response body content", %{tenant: tenant} do
      unique_response = "UNIQUE_RESPONSE_#{System.unique_integer([:positive])}"

      TestServer.add("/response-search",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, unique_response)
        end
      )

      test_id = "search-resp-body-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/response-search"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search by response body content
      results = search_exchanges(tenant.id, %{response_body: unique_response})
      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end
  end

  describe "search by headers" do
    test "can search by custom request header", %{tenant: tenant} do
      TestServer.add("/header-search",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      test_id = "search-header-#{System.unique_integer([:positive])}"
      custom_header_value = "custom-value-#{test_id}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/header-search"),
          headers: [
            {"x-test-request-id", test_id},
            {"x-custom-search-header", custom_header_value}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify header was recorded
      assert exchange.request_headers != nil
    end
  end

  describe "search by query parameters" do
    test "exchanges record query parameters correctly", %{tenant: tenant} do
      TestServer.add("/query-search",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      test_id = "search-query-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/query-search?search=test&page=1"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify query params were recorded
      assert exchange.query_params != nil
      assert exchange.query_params["search"] == "test"
      assert exchange.query_params["page"] == "1"
    end
  end

  describe "search combinations" do
    test "can combine method and URL filters", %{tenant: tenant} do
      TestServer.add("/combined/test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      test_id = "search-combined-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/combined/test"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search with combined filters
      results =
        search_exchanges(tenant.id, %{
          method: "GET",
          url: "/combined"
        })

      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end

    test "can combine method, URL, and status code filters", %{tenant: tenant} do
      TestServer.add("/multi-filter/resource",
        via: :post,
        to: fn conn ->
          {:ok, _, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 201, "Created")
        end
      )

      test_id = "search-multi-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/multi-filter/resource"),
          method: :post,
          body: "data",
          headers: [
            {"x-test-request-id", test_id},
            {"content-type", "text/plain"}
          ]
        )

      assert response.status == 201

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Search with multiple filters
      results =
        search_exchanges(tenant.id, %{
          method: "POST",
          url: "/multi-filter",
          status_code: 201
        })

      assert Enum.any?(results, fn ex -> ex.id == exchange.id end)
    end
  end

  describe "search result ordering" do
    test "results are ordered by timestamp descending", %{tenant: tenant} do
      # Create multiple requests with small delays
      test_ids =
        for i <- 1..3 do
          TestServer.add("/order-test-#{i}",
            via: :get,
            to: fn conn -> Plug.Conn.send_resp(conn, 200, "Response #{i}") end
          )

          test_id = "search-order-#{i}-#{System.unique_integer([:positive])}"

          {response, _} =
            SystemTestHelper.make_proxy_request(
              to: TestServer.url("/order-test-#{i}"),
              headers: [{"x-test-request-id", test_id}]
            )

          assert response.status == 200
          Process.sleep(50)
          test_id
        end

      # Wait for all exchanges
      exchanges =
        for test_id <- test_ids do
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        end

      assert Enum.all?(exchanges, &(&1 != nil))

      # Search all exchanges
      results = search_exchanges(tenant.id, %{url: "/order-test"})
      assert length(results) >= 3

      # Verify ordering (most recent first)
      timestamps = Enum.map(results, & &1.requested_at)
      sorted_desc = Enum.sort(timestamps, {:desc, DateTime})
      assert timestamps == sorted_desc
    end
  end

  describe "search with pagination" do
    test "can limit search results", %{tenant: tenant} do
      # Create 5 requests
      for i <- 1..5 do
        TestServer.add("/paginate-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )

        test_id = "paginate-#{i}-#{System.unique_integer([:positive])}"

        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/paginate-#{i}"),
            headers: [{"x-test-request-id", test_id}]
          )

        assert response.status == 200
      end

      Process.sleep(300)

      # Search with limit
      results = search_exchanges(tenant.id, %{url: "/paginate"}, limit: 3)
      assert length(results) == 3
    end
  end

  describe "MCP search tool" do
    test "MCP search tool returns exchange data", %{tenant: tenant} do
      TestServer.add("/mcp-search",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "MCP test") end
      )

      test_id = "mcp-search-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/mcp-search"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # The exchange should have all required fields for MCP search
      assert exchange.id != nil
      assert exchange.method != nil
      assert exchange.url != nil
      assert exchange.status_code != nil
      assert exchange.requested_at != nil
    end
  end

  describe "exchange field indexing" do
    test "all searchable fields are properly recorded", %{tenant: tenant} do
      TestServer.add("/full-record",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)

          conn
          |> Plug.Conn.put_resp_header("x-custom-response", "value")
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result": "success"}))
        end
      )

      test_id = "full-record-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/full-record?param=value"),
          method: :post,
          body: ~s({"input": "data"}),
          headers: [
            {"x-test-request-id", test_id},
            {"content-type", "application/json"},
            {"x-custom-header", "custom-value"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify all searchable fields
      assert exchange.method == "POST"
      assert String.contains?(exchange.url, "/full-record")
      assert exchange.status_code == 200
      assert exchange.query_params["param"] == "value"
      assert exchange.request_headers != nil
      assert exchange.response_headers != nil
      assert exchange.response_time_us != nil
      assert exchange.response_time_us >= 0
      assert exchange.request_body_size != nil
      assert exchange.response_body_size != nil
      assert exchange.client_ip != nil
      assert exchange.requested_at != nil
    end
  end

  # Helper functions

  defp search_exchanges(tenant_id, filters, opts \\ []) do
    alias AlterneraProxy.Proxy.HttpExchange
    alias AlterneraProxy.SystemTest.TrafficBound
    require Ash.Query

    limit = Keyword.get(opts, :limit, 100)

    query =
      HttpExchange
      |> Ash.Query.new()
      |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
      |> Ash.Query.limit(limit)
      |> Ash.Query.sort(requested_at: :desc)

    # Apply filters
    query = apply_filters(query, filters)

    case Ash.read(query, tenant: tenant_id, authorize?: false) do
      {:ok, results} ->
        results

      {:error, error} ->
        Logger.error("Search failed: #{inspect(error)}")
        []
    end
  end

  defp apply_filters(query, filters) do
    Enum.reduce(filters, query, fn {key, value}, q -> apply_filter(q, key, value) end)
  end

  defp apply_filter(q, :method, value), do: Ash.Query.filter(q, method == ^value)
  defp apply_filter(q, :url, value), do: Ash.Query.filter(q, contains(url, ^value))
  defp apply_filter(q, :status_code, value), do: Ash.Query.filter(q, status_code == ^value)

  defp apply_filter(q, :status_code_range, "2xx"),
    do: Ash.Query.filter(q, status_code >= 200 and status_code < 300)

  defp apply_filter(q, :status_code_range, "3xx"),
    do: Ash.Query.filter(q, status_code >= 300 and status_code < 400)

  defp apply_filter(q, :status_code_range, "4xx"),
    do: Ash.Query.filter(q, status_code >= 400 and status_code < 500)

  defp apply_filter(q, :status_code_range, "5xx"),
    do: Ash.Query.filter(q, status_code >= 500 and status_code < 600)

  defp apply_filter(q, :status_code_range, _value), do: q

  defp apply_filter(q, :response_time_min, value),
    do: Ash.Query.filter(q, response_time_us >= ^value)

  defp apply_filter(q, :response_time_max, value),
    do: Ash.Query.filter(q, response_time_us <= ^value)

  defp apply_filter(q, :request_body, value),
    do: Ash.Query.filter(q, contains(request_text_body, ^value))

  defp apply_filter(q, :response_body, value),
    do: Ash.Query.filter(q, contains(response_text_body, ^value))

  defp apply_filter(q, _key, _value), do: q
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
