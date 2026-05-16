# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.RoutingTransformationsTest do
  @moduledoc """
  System tests for routing rule transformations.

  Tests verify all transformation types work correctly:
  - Header transformations (add, remove, modify, regex_replace, append, prepend)
  - Query parameter transformations (add, remove, modify)
  - Path transformations (prefix, strip_prefix, rewrite)
  - Body transformations (replace, append, prepend, regex_replace, json_set, json_remove)
  - URL rewriting (rewrite_host, rewrite_url)
  - Protocol transformation (http/https)
  - Response transformations

  Run with: elixir system_test/routing_transformations_test.exs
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

    # Clean up ALL rules at start to ensure clean state
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_rules(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test rules before each test
    cleanup_all_test_rules(tenant.id, api_key)

    on_exit(fn ->
      cleanup_all_test_rules(tenant.id, api_key)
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
        Logger.error("Failed to create rule: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      _ -> :ok
    end
  end

  defp list_rules(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        rules = get_in(body, ["data"]) || []
        {:ok, rules}

      _ ->
        {:ok, []}
    end
  end

  defp cleanup_all_rules(tenant_id, api_key) do
    case list_rules(tenant_id, api_key) do
      {:ok, rules} ->
        Enum.each(rules, fn rule ->
          delete_rule(tenant_id, rule["id"], api_key)
        end)

      _ ->
        :ok
    end
  end

  defp cleanup_all_test_rules(tenant_id, api_key) do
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

  defp wait_for_rule_propagation, do: Process.sleep(200)

  defp test_server_url(path) do
    TestServer.url(path)
  end

  describe "header transformations" do
    test "adds header with add action", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Add header",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Custom-Header" => "custom-value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/header-add",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-custom-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/header-add"))

      assert response.status == 200
      assert response.body == "custom-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "removes header with remove action", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Remove header",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "remove" => ["X-Remove-Me"]}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/header-remove",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-remove-me") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "removed")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/header-remove"),
          headers: [{"X-Remove-Me", "should-be-gone"}]
        )

      assert response.status == 200
      assert response.body == "removed"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "modifies existing header with modify action", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Modify header",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "modify" => %{"X-Modify-Me" => "modified-value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/header-modify",
        via: :get,
        to: fn conn ->
          header_value = Plug.Conn.get_req_header(conn, "x-modify-me") |> List.first()
          Plug.Conn.send_resp(conn, 200, header_value || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/header-modify"),
          headers: [{"X-Modify-Me", "original-value"}]
        )

      assert response.status == 200
      assert response.body == "modified-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "query parameter transformations" do
    test "adds query parameter", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Add query param",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "query", "add" => %{"added_param" => "added_value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/query-add",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          added_param = conn.query_params["added_param"]
          Plug.Conn.send_resp(conn, 200, added_param || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/query-add"))

      assert response.status == 200
      assert response.body == "added_value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "removes query parameter", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Remove query param",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "query", "remove" => ["remove_me"]}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/query-remove",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          removed_param = conn.query_params["remove_me"]
          Plug.Conn.send_resp(conn, 200, removed_param || "removed")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/query-remove?remove_me=should-be-gone")
        )

      assert response.status == 200
      assert response.body == "removed"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "modifies query parameter", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Modify query param",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "query", "modify" => %{"modify_me" => "new_value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/query-modify",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          param_value = conn.query_params["modify_me"]
          Plug.Conn.send_resp(conn, 200, param_value || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/query-modify?modify_me=old_value")
        )

      assert response.status == 200
      assert response.body == "new_value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "path transformations" do
    test "adds prefix to path", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Path prefix",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "path", "action" => "prefix", "value" => "/api/v1"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # The upstream server should receive /api/v1/original-path
      TestServer.add("/api/v1/original-path",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/original-path"))

      assert response.status == 200
      assert response.body == "path=/api/v1/original-path"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "strips prefix from path", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Strip path prefix",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "path", "action" => "strip_prefix", "value" => "/api/v1"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # The upstream server should receive /users (with /api/v1 stripped)
      TestServer.add("/users",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/v1/users"))

      assert response.status == 200
      assert response.body == "path=/users"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "rewrites path completely", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Rewrite path",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "path", "action" => "rewrite", "value" => "/new-destination"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/new-destination",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/old-path"))

      assert response.status == 200
      assert response.body == "path=/new-destination"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "rewrites path using legacy format", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Legacy rewrite",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "rewrite", "new_path" => "/legacy-destination"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/legacy-destination",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "path=#{conn.request_path}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/any-path"))

      assert response.status == 200
      assert response.body == "path=/legacy-destination"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "body transformations" do
    # FR-027 / feature 024 T064: body-mutating rule actions retired.
    @describetag :byte_faithful_incompatible
    test "replaces request body", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Replace body",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "body", "action" => "replace", "value" => "replaced-body"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/body-replace",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "received=#{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/body-replace"),
          body: "original-body"
        )

      assert response.status == 200
      assert response.body == "received=replaced-body"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "POST"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "appends to request body", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Append body",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "body", "action" => "append", "value" => "-appended"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/body-append",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "received=#{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/body-append"),
          body: "original"
        )

      assert response.status == 200
      assert response.body == "received=original-appended"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "POST"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "prepends to request body", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Prepend body",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "body", "action" => "prepend", "value" => "prepended-"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/body-prepend",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "received=#{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/body-prepend"),
          body: "original"
        )

      assert response.status == 200
      assert response.body == "received=prepended-original"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "POST"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "regex replaces in request body", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Regex replace body",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{
                "type" => "body",
                "action" => "regex_replace",
                "pattern" => "secret-\\d+",
                "replacement" => "REDACTED"
              }
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/body-regex",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "received=#{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/body-regex"),
          body: "data with secret-12345 inside"
        )

      assert response.status == 200
      assert response.body == "received=data with REDACTED inside"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "POST"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "sets JSON field in request body", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: JSON set field",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{
                "type" => "body",
                "action" => "json_set",
                "field" => "injected",
                "value" => "injected-value"
              }
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/body-json-set",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          json = Jason.decode!(body)
          Plug.Conn.send_resp(conn, 200, json["injected"] || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/body-json-set"),
          body: Jason.encode!(%{"existing" => "data"}),
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == "injected-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "POST"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "removes JSON field from request body", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: JSON remove field",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "body", "action" => "json_remove", "field" => "secret"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/body-json-remove",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          json = Jason.decode!(body)
          has_secret = Map.has_key?(json, "secret")
          Plug.Conn.send_resp(conn, 200, if(has_secret, do: "still-there", else: "removed"))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/body-json-remove"),
          body: Jason.encode!(%{"secret" => "sensitive", "public" => "data"}),
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == "removed"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "POST"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "response transformations" do
    test "adds header to response", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Add response header",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Added-By-Proxy" => "true"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/response-header-add",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/response-header-add"))

      assert response.status == 200

      # Check response headers for the added header
      added_header =
        Enum.find_value(response.headers, fn
          {"x-added-by-proxy", value} ->
            value

          {key, value} when is_binary(key) ->
            if String.downcase(key) == "x-added-by-proxy", do: value

          _ ->
            nil
        end)

      assert added_header == "true" or added_header == ["true"]

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "removes header from response", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Remove response header",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            response_transformations: [
              %{"type" => "headers", "remove" => ["X-Server-Internal"]}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/response-header-remove",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-server-internal", "secret-info")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/response-header-remove"))

      assert response.status == 200

      # Check that the header was removed
      internal_header =
        Enum.find_value(response.headers, fn
          {"x-server-internal", value} ->
            value

          {key, value} when is_binary(key) ->
            if String.downcase(key) == "x-server-internal", do: value

          _ ->
            nil
        end)

      assert internal_header == nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "multiple transformations" do
    test "applies multiple transformations in sequence", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Multiple transformations",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-First" => "1"}},
              %{"type" => "headers", "add" => %{"X-Second" => "2"}},
              %{"type" => "query", "add" => %{"added" => "true"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/multi-transform",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.fetch_query_params(conn)
          first = Plug.Conn.get_req_header(conn, "x-first") |> List.first()
          second = Plug.Conn.get_req_header(conn, "x-second") |> List.first()
          added = conn.query_params["added"]

          result = "first=#{first},second=#{second},added=#{added}"
          Plug.Conn.send_resp(conn, 200, result)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/multi-transform"))

      assert response.status == 200
      assert response.body == "first=1,second=2,added=true"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "applies both request and response transformations", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Request and response transformations",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Request-Transform" => "applied"}}
            ],
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Response-Transform" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/req-resp-transform",
        via: :get,
        to: fn conn ->
          req_header = Plug.Conn.get_req_header(conn, "x-request-transform") |> List.first()
          Plug.Conn.send_resp(conn, 200, "request=#{req_header}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/req-resp-transform"))

      assert response.status == 200
      assert response.body == "request=applied"

      # Check response header was added
      resp_header =
        Enum.find_value(response.headers, fn
          {"x-response-transform", value} ->
            value

          {key, value} when is_binary(key) ->
            if String.downcase(key) == "x-response-transform", do: value

          _ ->
            nil
        end)

      assert resp_header == "applied" or resp_header == ["applied"]

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "transformation recording" do
    test "records that transformations were applied", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Recording transformations",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Transformed" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/transform-record",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/transform-record"))

      assert response.status == 200

      # Wait for exchange to be recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange != nil
      assert exchange.rules_applied == true
      assert is_list(exchange.applied_rule_ids)
      assert rule.id in exchange.applied_rule_ids
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
