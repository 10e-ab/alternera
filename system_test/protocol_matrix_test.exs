# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helper
Code.require_file("system_test/support/protocol_request_helper.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProtocolMatrixTest do
  @moduledoc """
  Comprehensive protocol matrix tests using Elixir 1.18+ parameterized tests.

  This module tests the full matrix of protocol combinations:
  - HTTP/1.1 cleartext (client → proxy, proxy → HTTP upstream)
  - HTTP/2 h2c cleartext (client → proxy, proxy → HTTP upstream)
  - HTTP/1.1 to HTTPS upstream (client → proxy, proxy → HTTPS upstream)
  - HTTP/2 ALPN to HTTPS upstream (client → proxy via ALPN, proxy → HTTPS upstream)

  The test suite runs 4 times, once for each protocol combination.

  Run with: ./system_test/run_system_test.sh system_test/protocol_matrix_test.exs
  Requires: Proxy server running on port 8888
  """

  alias Plug.Conn.Query
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.SystemTestHelper

  use ExUnit.Case,
    async: false,
    parameterize: ProtocolRequestHelper.full_protocol_matrix()

  require Logger

  @moduletag :system_test
  @moduletag :byte_faithful_incompatible
  @moduletag :protocol_matrix

  # Timeouts
  @test_timeout 30_000

  setup_all context do
    outbound_pref = Map.get(context, :outbound_protocol, :http1)
    expected_version = Map.get(context, :expected_protocol_version, nil)

    Logger.info("""
    ╔════════════════════════════════════════════════════════════╗
    ║  Protocol Matrix Test: #{String.pad_trailing(context.protocol_name, 35)}║
    ║  Inbound: #{String.pad_trailing(to_string(context.inbound_protocol), 20)}Upstream: #{String.pad_trailing(to_string(context.upstream_scheme), 10)}║
    ║  Outbound Pref: #{String.pad_trailing(to_string(outbound_pref), 15)}Expected: #{String.pad_trailing(to_string(expected_version), 15)}║
    ╚════════════════════════════════════════════════════════════╝
    """)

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

    # Configure tenant for the protocol
    tenant = SystemTestHelper.get_system_test_tenant()

    # Set inbound protocol preference
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, context.inbound_protocol)

    # Set outbound protocol preference
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, outbound_pref)

    # For HTTPS or h2c upstream, add localhost to SSL skip hosts
    if context.upstream_scheme in [:https, :h2c] do
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    end

    Logger.info("Configured tenant #{tenant.id} for #{context.protocol_name}")

    on_exit(fn ->
      # Restore HTTP/1.1 only mode and clear SSL skip hosts
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    :ok
  end

  setup context do
    # Start TestServer with appropriate scheme
    scheme = context.upstream_scheme

    server_opts =
      case scheme do
        :https ->
          [scheme: :https, http_server: {TestServer.HTTPServer.Bandit, []}]

        :h2c ->
          # h2c upstream requires HTTP server that accepts HTTP/2 cleartext
          # Bandit supports h2c automatically when using HTTP scheme
          [
            scheme: :http,
            http_server:
              {TestServer.HTTPServer.Bandit,
               [http_2_options: [default_local_settings: [max_concurrent_streams: 100]]]}
          ]

        :http ->
          [scheme: :http]
      end

    TestServer.start(server_opts)

    tenant = SystemTestHelper.get_system_test_tenant()

    %{
      tenant: tenant,
      protocol: context.protocol,
      protocol_name: context.protocol_name,
      upstream_scheme: context.upstream_scheme,
      expected_client_protocol: context.expected_client_protocol,
      expected_protocol_version: Map.get(context, :expected_protocol_version)
    }
  end

  # ==========================================================================
  # HTTP METHODS
  # ==========================================================================

  describe "HTTP methods" do
    test "GET request works correctly", ctx do
      TestServer.add("/get-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "GET OK") end
      )

      assert_request_works(ctx, :get, "/get-#{ctx.protocol}", nil, 200, "GET OK")
    end

    test "POST request with body works correctly", ctx do
      TestServer.add("/post-#{ctx.protocol}",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = "POST body for #{ctx.protocol_name}"
      assert_request_works(ctx, :post, "/post-#{ctx.protocol}", body, 200, body)
    end

    test "PUT request with JSON body works correctly", ctx do
      TestServer.add("/put-#{ctx.protocol}",
        via: :put,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = Jason.encode!(%{method: "PUT", protocol: ctx.protocol_name})

      assert_request_works(ctx, :put, "/put-#{ctx.protocol}", body, 200, body, [
        {"content-type", "application/json"}
      ])
    end

    test "DELETE request works correctly", ctx do
      TestServer.add("/delete-#{ctx.protocol}",
        via: :delete,
        to: fn conn -> Plug.Conn.send_resp(conn, 204, "") end
      )

      assert_request_works(ctx, :delete, "/delete-#{ctx.protocol}", nil, 204, "")
    end

    test "PATCH request with body works correctly", ctx do
      TestServer.add("/patch-#{ctx.protocol}",
        via: :patch,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = Jason.encode!(%{patch: "data"})

      assert_request_works(ctx, :patch, "/patch-#{ctx.protocol}", body, 200, body, [
        {"content-type", "application/json"}
      ])
    end

    test "HEAD request works correctly", ctx do
      TestServer.add("/head-#{ctx.protocol}",
        via: :head,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-header", "present")
          |> Plug.Conn.send_resp(200, "")
        end
      )

      {:ok, response, test_id} = make_protocol_request(ctx, :head, "/head-#{ctx.protocol}")

      assert response.status == 200, "#{ctx.protocol_name}: HEAD should return 200"
      # HEAD responses have no body
      assert response.body == "", "#{ctx.protocol_name}: HEAD should have empty body"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "HEAD"
    end

    test "OPTIONS request works correctly", ctx do
      TestServer.add("/options-#{ctx.protocol}",
        via: :options,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("allow", "GET, POST, OPTIONS")
          |> Plug.Conn.send_resp(200, "")
        end
      )

      {:ok, response, test_id} = make_protocol_request(ctx, :options, "/options-#{ctx.protocol}")

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "OPTIONS"
    end
  end

  # ==========================================================================
  # HEADERS
  # ==========================================================================

  describe "Header handling" do
    test "preserves single custom header", ctx do
      TestServer.add("/header-single-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          value = Plug.Conn.get_req_header(conn, "x-custom") |> List.first() || "missing"
          Plug.Conn.send_resp(conn, 200, value)
        end
      )

      {:ok, response, _} =
        make_protocol_request(ctx, :get, "/header-single-#{ctx.protocol}",
          headers: [{"x-custom", "test-value"}]
        )

      assert response.body == "test-value", "#{ctx.protocol_name}: Custom header not preserved"
    end

    test "preserves multiple custom headers", ctx do
      TestServer.add("/header-multi-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          h1 = Plug.Conn.get_req_header(conn, "x-first") |> List.first() || ""
          h2 = Plug.Conn.get_req_header(conn, "x-second") |> List.first() || ""
          h3 = Plug.Conn.get_req_header(conn, "x-third") |> List.first() || ""
          Plug.Conn.send_resp(conn, 200, "#{h1}:#{h2}:#{h3}")
        end
      )

      {:ok, response, _} =
        make_protocol_request(ctx, :get, "/header-multi-#{ctx.protocol}",
          headers: [
            {"x-first", "one"},
            {"x-second", "two"},
            {"x-third", "three"}
          ]
        )

      assert response.body == "one:two:three",
             "#{ctx.protocol_name}: Multiple headers not preserved"
    end

    test "handles headers with special characters", ctx do
      TestServer.add("/header-special-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          value = Plug.Conn.get_req_header(conn, "x-special") |> List.first() || "missing"
          Plug.Conn.send_resp(conn, 200, value)
        end
      )

      special_value = "value with spaces, commas; and=equals"

      {:ok, response, _} =
        make_protocol_request(ctx, :get, "/header-special-#{ctx.protocol}",
          headers: [{"x-special", special_value}]
        )

      assert response.body == special_value
    end

    test "response headers are forwarded to client", ctx do
      TestServer.add("/header-response-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-response-header", "response-value")
          |> Plug.Conn.put_resp_header("x-another-header", "another-value")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {:ok, response, _} = make_protocol_request(ctx, :get, "/header-response-#{ctx.protocol}")

      # Find headers in response (case-insensitive)
      response_header =
        Enum.find_value(response.headers, fn {k, v} ->
          if String.downcase(k) == "x-response-header", do: v
        end)

      assert response_header == "response-value",
             "#{ctx.protocol_name}: Response header not forwarded"
    end
  end

  # ==========================================================================
  # QUERY PARAMETERS
  # ==========================================================================

  describe "Query parameters" do
    test "preserves simple query parameters", ctx do
      TestServer.add("/query-simple-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, conn.query_string) end
      )

      {:ok, response, _} =
        make_protocol_request(ctx, :get, "/query-simple-#{ctx.protocol}?foo=bar&baz=qux")

      assert response.body =~ "foo=bar"
      assert response.body =~ "baz=qux"
    end

    test "handles URL-encoded query parameters", ctx do
      TestServer.add("/query-encoded-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          params = Query.decode(conn.query_string)
          Plug.Conn.send_resp(conn, 200, Jason.encode!(params))
        end
      )

      {:ok, response, _} =
        make_protocol_request(
          ctx,
          :get,
          "/query-encoded-#{ctx.protocol}?message=hello%20world&special=%26%3D%3F"
        )

      params = Jason.decode!(response.body)
      assert params["message"] == "hello world"
      assert params["special"] == "&=?"
    end

    test "handles empty query parameters", ctx do
      TestServer.add("/query-empty-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          params = Query.decode(conn.query_string)
          Plug.Conn.send_resp(conn, 200, Jason.encode!(params))
        end
      )

      {:ok, response, _} =
        make_protocol_request(ctx, :get, "/query-empty-#{ctx.protocol}?empty=&present=value")

      params = Jason.decode!(response.body)
      assert params["empty"] == ""
      assert params["present"] == "value"
    end

    test "handles query parameters with arrays", ctx do
      TestServer.add("/query-array-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          params = Query.decode(conn.query_string)
          Plug.Conn.send_resp(conn, 200, Jason.encode!(params))
        end
      )

      {:ok, response, _} =
        make_protocol_request(
          ctx,
          :get,
          "/query-array-#{ctx.protocol}?items[]=one&items[]=two&items[]=three"
        )

      params = Jason.decode!(response.body)
      assert params["items"] == ["one", "two", "three"]
    end
  end

  # ==========================================================================
  # RESPONSE STATUS CODES
  # ==========================================================================

  describe "Response status codes" do
    test "handles 2xx success responses", ctx do
      for {status, body} <- [{200, "OK"}, {201, "Created"}, {202, "Accepted"}] do
        path = "/status-#{status}-#{ctx.protocol}"

        TestServer.add(path,
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, status, body) end
        )

        {:ok, response, test_id} = make_protocol_request(ctx, :get, path)

        assert response.status == status, "#{ctx.protocol_name}: Expected #{status}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
        assert exchange.status_code == status
      end
    end

    test "handles 204 No Content correctly", ctx do
      TestServer.add("/status-204-#{ctx.protocol}",
        via: :delete,
        to: fn conn -> Plug.Conn.send_resp(conn, 204, "") end
      )

      {:ok, response, test_id} =
        make_protocol_request(ctx, :delete, "/status-204-#{ctx.protocol}")

      assert response.status == 204
      assert response.body == ""

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.status_code == 204
    end

    test "handles 3xx redirect responses", ctx do
      TestServer.add("/redirect-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "/redirected")
          |> Plug.Conn.send_resp(302, "Redirecting...")
        end
      )

      {:ok, response, test_id} = make_protocol_request(ctx, :get, "/redirect-#{ctx.protocol}")

      assert response.status == 302

      location =
        Enum.find_value(response.headers, fn {k, v} ->
          if String.downcase(k) == "location", do: v
        end)

      assert location == "/redirected"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.status_code == 302
    end

    test "handles 4xx client error responses", ctx do
      for status <- [400, 401, 403, 404, 422, 429] do
        path = "/error-#{status}-#{ctx.protocol}"

        TestServer.add(path,
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, status, "Error #{status}") end
        )

        {:ok, response, test_id} = make_protocol_request(ctx, :get, path)

        assert response.status == status

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
        assert exchange.status_code == status
      end
    end

    test "handles 5xx server error responses", ctx do
      for status <- [500, 502, 503, 504] do
        path = "/server-error-#{status}-#{ctx.protocol}"

        TestServer.add(path,
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, status, "Server Error #{status}") end
        )

        {:ok, response, test_id} = make_protocol_request(ctx, :get, path)

        assert response.status == status

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
        assert exchange.status_code == status
      end
    end
  end

  # ==========================================================================
  # BODY HANDLING
  # ==========================================================================

  describe "Request body handling" do
    test "handles empty request body", ctx do
      TestServer.add("/body-empty-#{ctx.protocol}",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          size = byte_size(body)
          Plug.Conn.send_resp(conn, 200, "size:#{size}")
        end
      )

      {:ok, response, _} =
        make_protocol_request(ctx, :post, "/body-empty-#{ctx.protocol}",
          headers: [{"content-type", "text/plain"}]
        )

      assert response.body == "size:0"
    end

    test "handles small request body", ctx do
      TestServer.add("/body-small-#{ctx.protocol}",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = "Small body content"

      {:ok, response, test_id} =
        make_protocol_request(ctx, :post, "/body-small-#{ctx.protocol}",
          body: body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.body == body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.request_body_size == byte_size(body)
    end

    test "handles medium request body (10KB)", ctx do
      TestServer.add("/body-medium-#{ctx.protocol}",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "size:#{byte_size(body)}")
        end
      )

      body = String.duplicate("x", 10 * 1024)

      {:ok, response, test_id} =
        make_protocol_request(ctx, :post, "/body-medium-#{ctx.protocol}",
          body: body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.body == "size:10240"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.request_body_size == 10 * 1024
    end

    test "handles JSON request body", ctx do
      TestServer.add("/body-json-#{ctx.protocol}",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          data = Jason.decode!(body)
          Plug.Conn.send_resp(conn, 200, Jason.encode!(%{received: data}))
        end
      )

      body = Jason.encode!(%{name: "test", values: [1, 2, 3], nested: %{key: "value"}})

      {:ok, response, _} =
        make_protocol_request(ctx, :post, "/body-json-#{ctx.protocol}",
          body: body,
          headers: [{"content-type", "application/json"}]
        )

      result = Jason.decode!(response.body)
      assert result["received"]["name"] == "test"
      assert result["received"]["values"] == [1, 2, 3]
    end
  end

  describe "Response body handling" do
    test "handles empty response body", ctx do
      TestServer.add("/resp-empty-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "") end
      )

      {:ok, response, test_id} = make_protocol_request(ctx, :get, "/resp-empty-#{ctx.protocol}")

      assert response.status == 200
      assert response.body == ""

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.response_body_size == 0
    end

    test "handles small response body", ctx do
      body = "Small response content"

      TestServer.add("/resp-small-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, body) end
      )

      {:ok, response, test_id} = make_protocol_request(ctx, :get, "/resp-small-#{ctx.protocol}")

      assert response.body == body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.response_body_size == byte_size(body)
    end

    test "handles medium response body (10KB)", ctx do
      body = String.duplicate("y", 10 * 1024)

      TestServer.add("/resp-medium-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, body) end
      )

      {:ok, response, test_id} = make_protocol_request(ctx, :get, "/resp-medium-#{ctx.protocol}")

      assert byte_size(response.body) == 10 * 1024

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.response_body_size == 10 * 1024
    end

    test "handles JSON response body", ctx do
      data = %{status: "ok", items: [1, 2, 3], meta: %{page: 1, total: 100}}

      TestServer.add("/resp-json-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(data))
        end
      )

      {:ok, response, _} = make_protocol_request(ctx, :get, "/resp-json-#{ctx.protocol}")

      result = Jason.decode!(response.body)
      assert result["status"] == "ok"
      assert result["items"] == [1, 2, 3]
    end
  end

  # ==========================================================================
  # RECORDING VERIFICATION
  # ==========================================================================

  describe "Exchange recording" do
    test "records client_protocol correctly", ctx do
      TestServer.add("/record-protocol-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {:ok, _, test_id} = make_protocol_request(ctx, :get, "/record-protocol-#{ctx.protocol}")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange != nil

      # CRITICAL VERIFICATION: Ensure the correct protocol was actually used
      Logger.info("""
      ✓ Protocol verification for #{ctx.protocol_name}:
        Expected: #{ctx.expected_client_protocol}
        Recorded: #{exchange.client_protocol}
        Match: #{exchange.client_protocol == ctx.expected_client_protocol}
      """)

      assert exchange.client_protocol == ctx.expected_client_protocol,
             "#{ctx.protocol_name}: Expected client_protocol '#{ctx.expected_client_protocol}', got '#{exchange.client_protocol}'"
    end

    test "records protocol_version (outbound protocol) correctly", ctx do
      # Only verify if expected_protocol_version is set (not nil for CONNECT tunnels)
      if ctx.expected_protocol_version do
        TestServer.add("/record-outbound-#{ctx.protocol}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )

        {:ok, _, test_id} = make_protocol_request(ctx, :get, "/record-outbound-#{ctx.protocol}")

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
        assert exchange != nil

        Logger.info("""
        ✓ Outbound protocol verification for #{ctx.protocol_name}:
          Expected: #{ctx.expected_protocol_version}
          Recorded: #{exchange.protocol_version}
          Match: #{exchange.protocol_version == ctx.expected_protocol_version}
        """)

        assert exchange.protocol_version == ctx.expected_protocol_version,
               "#{ctx.protocol_name}: Expected protocol_version '#{ctx.expected_protocol_version}', got '#{exchange.protocol_version}'"
      else
        Logger.info("Skipping protocol_version check for #{ctx.protocol_name} (CONNECT tunnel)")
      end
    end

    test "records request method correctly", ctx do
      for method <- [:get, :post, :put, :delete, :patch] do
        path = "/record-method-#{method}-#{ctx.protocol}"

        TestServer.add(path,
          via: method,
          to: fn conn ->
            if method == :delete do
              Plug.Conn.send_resp(conn, 204, "")
            else
              {:ok, _body, conn} = Plug.Conn.read_body(conn)
              Plug.Conn.send_resp(conn, 200, "OK")
            end
          end
        )

        body = if method in [:post, :put, :patch], do: "body", else: nil
        {:ok, _, test_id} = make_protocol_request(ctx, method, path, body: body)

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
        assert exchange.method == String.upcase(to_string(method))
      end
    end

    test "records URL correctly with correct scheme", ctx do
      TestServer.add("/record-url-test-path-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {:ok, _, test_id} =
        make_protocol_request(ctx, :get, "/record-url-test-path-#{ctx.protocol}?param=value")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange.url =~ "/record-url-test-path-#{ctx.protocol}"
      assert exchange.url =~ "param=value" or exchange.query_params["param"] == "value"

      # Verify the URL scheme matches the upstream scheme
      # h2c uses http:// (plain HTTP with HTTP/2), https uses https://
      expected_scheme =
        case ctx.upstream_scheme do
          :http -> "http://"
          :h2c -> "http://"
          :https -> "https://"
        end

      Logger.info("""
      ✓ URL scheme verification for #{ctx.protocol_name}:
        Upstream scheme: #{ctx.upstream_scheme}
        Expected URL prefix: #{expected_scheme}
        Recorded URL: #{exchange.url}
        Match: #{String.starts_with?(exchange.url, expected_scheme)}
      """)

      assert String.starts_with?(exchange.url, expected_scheme),
             "#{ctx.protocol_name}: Expected URL to start with '#{expected_scheme}', got '#{exchange.url}'"
    end

    test "records request headers", ctx do
      TestServer.add("/record-headers-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {:ok, _, test_id} =
        make_protocol_request(ctx, :get, "/record-headers-#{ctx.protocol}",
          headers: [{"x-custom-recorded", "recorded-value"}]
        )

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)

      # Check headers (could be map or list depending on implementation)
      headers = exchange.request_headers

      found =
        case headers do
          %{} ->
            Map.get(headers, "x-custom-recorded") != nil or
              Map.get(headers, "X-Custom-Recorded") != nil

          list when is_list(list) ->
            Enum.any?(list, fn {k, _v} -> String.downcase(k) == "x-custom-recorded" end)

          _ ->
            false
        end

      assert found, "#{ctx.protocol_name}: Custom header not recorded in exchange"
    end

    test "records response time", ctx do
      # Add a small delay to ensure measurable response time
      TestServer.add("/record-time-#{ctx.protocol}",
        via: :get,
        to: fn conn ->
          Process.sleep(50)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {:ok, _, test_id} = make_protocol_request(ctx, :get, "/record-time-#{ctx.protocol}")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)

      assert exchange.response_time_us >= 50_000,
             "#{ctx.protocol_name}: Response time should be >= 50ms, got #{div(exchange.response_time_us, 1000)}ms"
    end

    test "records tenant_id correctly", ctx do
      TestServer.add("/record-tenant-#{ctx.protocol}",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {:ok, _, test_id} = make_protocol_request(ctx, :get, "/record-tenant-#{ctx.protocol}")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)

      # tenant_id could be binary UUID or string
      tenant_id =
        case exchange.tenant_id do
          <<_::128>> -> Ecto.UUID.cast!(exchange.tenant_id)
          id when is_binary(id) -> id
        end

      assert tenant_id == ctx.tenant.id, "#{ctx.protocol_name}: tenant_id mismatch"
    end
  end

  # ==========================================================================
  # HELPER FUNCTIONS
  # ==========================================================================

  defp make_protocol_request(ctx, method, path, opts \\ []) do
    url = TestServer.url(path)
    body = Keyword.get(opts, :body)
    headers = Keyword.get(opts, :headers, [])

    # Choose protocol based on context
    # The inbound protocol determines what client protocol to use
    # h2c = HTTP/2 cleartext (prior knowledge mode)
    protocol =
      case ctx.protocol do
        # HTTP/1.1 inbound protocols (use HTTP/1.1 client)
        p when p in [:http1_http1, :http1_http2, :http1_https] -> :http1
        # HTTP/2 inbound protocols (use h2c client)
        :http2_http1 -> :h2c
        # HTTPS upstream with CONNECT tunnel (always HTTP/1.1 for CONNECT)
        :https2_https1 -> :http1
        # Legacy names for backwards compatibility
        :http1 -> :http1
        :h2c -> :h2c
        :http1_to_https -> :http1
        other -> other
      end

    ProtocolRequestHelper.make_request(
      protocol: protocol,
      method: method,
      url: url,
      body: body,
      headers: headers,
      timeout: @test_timeout
    )
  end

  defp assert_request_works(
         ctx,
         method,
         path,
         body,
         expected_status,
         expected_body,
         headers \\ []
       ) do
    {:ok, response, test_id} =
      make_protocol_request(ctx, method, path, body: body, headers: headers)

    assert response.status == expected_status,
           "#{ctx.protocol_name}: Expected status #{expected_status}, got #{response.status}"

    if expected_body != "" do
      assert response.body == expected_body,
             "#{ctx.protocol_name}: Body mismatch"
    end

    exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
    assert exchange != nil, "#{ctx.protocol_name}: Exchange should be recorded"
    assert exchange.method == String.upcase(to_string(method))

    {response, test_id, exchange}
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
