# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Load protocol helper
Code.require_file("system_test/support/protocol_request_helper.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ProtocolFeaturesTest do
  @moduledoc """
  Parameterized tests for proxy features across HTTP/1.1 and HTTP/2.

  This module tests that key proxy features work identically across protocols:
  - Pipelines (conditions and transformations)
  - Mocks (response overrides)
  - Spies (request assertions)
  - Header transformations
  - Body transformations

  These tests are critical because features might work on HTTP/1.1 but fail on HTTP/2
  due to differences in header handling, pseudo-headers, framing, etc.

  Run with: ./system_test/run_system_test.sh system_test/protocol_features_test.exs
  """

  use ExUnit.Case,
    async: false,
    # In basic identity mode (TEST_AUTH_MODE=basic) the h2c parameter is
    # dropped: h2c prior-knowledge has no credential path (per-parameter
    # requires_ip_auth tagging is impossible — see identity-inventory.md).
    parameterize:
      Enum.reject(
        [
          %{
            protocol: :http1,
            protocol_name: "HTTP/1.1",
            inbound_protocol: :http1,
            expected_client_protocol: "HTTP/1.1"
          },
          %{
            protocol: :h2c,
            protocol_name: "HTTP/2 (h2c)",
            inbound_protocol: :http2,
            expected_client_protocol: "HTTP/2"
          }
        ],
        fn config ->
          # Fully qualified: the `alias` below is not in scope yet inside
          # this `use` expression.
          # credo:disable-for-next-line Credo.Check.Design.AliasUsage
          config.protocol == :h2c and AlterneraProxy.SystemTest.TestIdentity.mode() == :basic
        end
      )

  require Logger
  require Ash.Query

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SystemTest.ProtocolRequestHelper
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound

  @moduletag :system_test
  @moduletag :protocol_features

  setup_all context do
    Logger.info("""
    ╔══════════════════════════════════════════════════════════════════╗
    ║  Protocol Features Test: #{String.pad_trailing(context.protocol_name, 38)}║
    ║  Testing: Pipelines, Mocks, Spies, Transformations          ║
    ╚══════════════════════════════════════════════════════════════════╝
    """)

    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, context.inbound_protocol)
    # Force HTTP/1.1 for outbound connections since TestServer expects HTTP/1.1
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      # Clean up any pipelines/tests we created
      cleanup_test_artifacts(tenant.id)
    end)

    :ok
  end

  setup context do
    TestServer.start(scheme: :http)
    tenant = SystemTestHelper.get_system_test_tenant()

    # Clean up before each test
    cleanup_test_artifacts(tenant.id)

    %{
      tenant: tenant,
      protocol: context.protocol,
      protocol_name: context.protocol_name,
      expected_client_protocol: context.expected_client_protocol
    }
  end

  # ==========================================================================
  # PIPELINES - CONDITIONS
  # ==========================================================================

  describe "Pipelines - URL path conditions" do
    test "pipeline matches exact path", ctx do
      # Create a pipeline that matches /exact-path
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "exact-path-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [%{"type" => "path", "operator" => "equals", "value" => "/exact-path-match"}],
        request_transformations: [
          %{"type" => "headers", "add" => %{"x-pipeline-matched" => "exact-path"}}
        ]
      })

      TestServer.add("/exact-path-match",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-pipeline-matched") |> List.first()
          Plug.Conn.send_resp(conn, 200, "pipeline-header:#{header}")
        end
      )

      {:ok, response, test_id} = make_request(ctx, :get, "/exact-path-match")

      assert response.status == 200
      assert response.body == "pipeline-header:exact-path",
             "#{ctx.protocol_name}: Pipeline should have added x-pipeline-matched header"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange != nil
      assert exchange.pipelines_applied == true, "#{ctx.protocol_name}: pipelines_applied should be true"
      # Verify inbound protocol (client -> proxy)
      assert exchange.client_protocol == ctx.expected_client_protocol,
             "#{ctx.protocol_name}: client_protocol should be #{ctx.expected_client_protocol}, got #{exchange.client_protocol}"
      # Verify outbound protocol (proxy -> upstream) - TestServer uses HTTP/1.1
      assert exchange.upstream_protocol == "HTTP/1.1",
             "#{ctx.protocol_name}: upstream_protocol (upstream) should be HTTP/1.1, got #{exchange.upstream_protocol}"

      cleanup_pipeline(pipeline)
    end

    test "pipeline matches path prefix", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "prefix-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [%{"type" => "path", "operator" => "starts_with", "value" => "/api/v1"}],
        request_transformations: [
          %{"type" => "headers", "add" => %{"x-api-version" => "v1"}}
        ]
      })

      TestServer.add("/api/v1/users",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-api-version") |> List.first()
          Plug.Conn.send_resp(conn, 200, "api-version:#{header}")
        end
      )

      {:ok, response, _} = make_request(ctx, :get, "/api/v1/users")

      assert response.body == "api-version:v1",
             "#{ctx.protocol_name}: Path prefix pipeline should match"

      cleanup_pipeline(pipeline)
    end

    test "pipeline matches path regex", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "regex-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [%{"type" => "path", "operator" => "matches", "value" => "^/users/[0-9]+$"}],
        request_transformations: [
          %{"type" => "headers", "add" => %{"x-resource-type" => "user"}}
        ]
      })

      TestServer.add("/users/123",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-resource-type") |> List.first()
          Plug.Conn.send_resp(conn, 200, "resource:#{header}")
        end
      )

      {:ok, response, _} = make_request(ctx, :get, "/users/123")

      assert response.body == "resource:user",
             "#{ctx.protocol_name}: Path regex pipeline should match"

      cleanup_pipeline(pipeline)
    end
  end

  describe "Pipelines - Method conditions" do
    test "pipeline matches specific HTTP method", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "method-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [
          %{"type" => "path", "operator" => "equals", "value" => "/method-test"},
          %{"type" => "method", "operator" => "equals", "value" => "POST"}
        ],
        request_transformations: [
          %{"type" => "headers", "add" => %{"x-method-matched" => "post"}}
        ]
      })

      # POST should match
      TestServer.add("/method-test",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          header = Plug.Conn.get_req_header(conn, "x-method-matched") |> List.first()
          Plug.Conn.send_resp(conn, 200, "method-header:#{header}")
        end
      )

      {:ok, response, _} = make_request(ctx, :post, "/method-test", body: "test")
      assert response.body == "method-header:post",
             "#{ctx.protocol_name}: POST should match method condition"

      # GET should NOT match (no header added)
      TestServer.add("/method-test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-method-matched") |> List.first()
          Plug.Conn.send_resp(conn, 200, "method-header:#{header || "none"}")
        end
      )

      {:ok, response2, _} = make_request(ctx, :get, "/method-test")
      assert response2.body == "method-header:none",
             "#{ctx.protocol_name}: GET should not match method condition"

      cleanup_pipeline(pipeline)
    end
  end

  describe "Pipelines - Header conditions" do
    test "pipeline matches request header presence", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "header-presence-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [
          %{"type" => "path", "operator" => "starts_with", "value" => "/header-test"},
          %{"type" => "headers", "operator" => "contains_key", "value" => "x-custom-auth"}
        ],
        request_transformations: [
          %{"type" => "headers", "add" => %{"x-auth-validated" => "true"}}
        ]
      })

      # Add route twice - TestServer routes are consumed after each match
      header_test_handler = fn conn ->
        validated = Plug.Conn.get_req_header(conn, "x-auth-validated") |> List.first()
        Plug.Conn.send_resp(conn, 200, "validated:#{validated || "false"}")
      end

      TestServer.add("/header-test", via: :get, to: header_test_handler)
      TestServer.add("/header-test", via: :get, to: header_test_handler)

      # With header - should match
      {:ok, response, _} = make_request(ctx, :get, "/header-test",
        headers: [{"x-custom-auth", "token123"}]
      )
      assert response.body == "validated:true",
             "#{ctx.protocol_name}: Header presence condition should match"

      # Without header - should NOT match
      {:ok, response2, _} = make_request(ctx, :get, "/header-test")
      assert response2.body == "validated:false",
             "#{ctx.protocol_name}: Without header, condition should not match"

      cleanup_pipeline(pipeline)
    end

    test "pipeline matches request header value", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "header-value-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [
          %{"type" => "path", "operator" => "starts_with", "value" => "/auth-check"},
          %{"type" => "headers", "operator" => "equals", "key" => "authorization", "value" => "Bearer valid-token"}
        ],
        request_transformations: [
          %{"type" => "headers", "add" => %{"x-token-valid" => "yes"}}
        ]
      })

      # Add route twice - TestServer routes are consumed after each match
      auth_check_handler = fn conn ->
        valid = Plug.Conn.get_req_header(conn, "x-token-valid") |> List.first()
        Plug.Conn.send_resp(conn, 200, "token-valid:#{valid || "no"}")
      end

      TestServer.add("/auth-check", via: :get, to: auth_check_handler)
      TestServer.add("/auth-check", via: :get, to: auth_check_handler)

      # With correct token
      {:ok, response, _} = make_request(ctx, :get, "/auth-check",
        headers: [{"authorization", "Bearer valid-token"}]
      )
      assert response.body == "token-valid:yes",
             "#{ctx.protocol_name}: Correct auth header should match"

      # With wrong token
      {:ok, response2, _} = make_request(ctx, :get, "/auth-check",
        headers: [{"authorization", "Bearer wrong-token"}]
      )
      assert response2.body == "token-valid:no",
             "#{ctx.protocol_name}: Wrong auth header should not match"

      cleanup_pipeline(pipeline)
    end
  end

  # ==========================================================================
  # PIPELINES - TRANSFORMATIONS
  # ==========================================================================

  describe "Pipelines - Request transformations" do
    test "adds multiple request headers", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "add-headers-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [%{"type" => "path", "operator" => "equals", "value" => "/add-headers"}],
        request_transformations: [
          %{"type" => "headers", "add" => %{
            "x-header-one" => "value1",
            "x-header-two" => "value2",
            "x-protocol" => ctx.protocol_name
          }}
        ]
      })

      TestServer.add("/add-headers",
        via: :get,
        to: fn conn ->
          h1 = Plug.Conn.get_req_header(conn, "x-header-one") |> List.first() || ""
          h2 = Plug.Conn.get_req_header(conn, "x-header-two") |> List.first() || ""
          proto = Plug.Conn.get_req_header(conn, "x-protocol") |> List.first() || ""
          Plug.Conn.send_resp(conn, 200, "#{h1}|#{h2}|#{proto}")
        end
      )

      {:ok, response, _} = make_request(ctx, :get, "/add-headers")
      assert response.body == "value1|value2|#{ctx.protocol_name}",
             "#{ctx.protocol_name}: All headers should be added"

      cleanup_pipeline(pipeline)
    end

    test "removes request headers", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "remove-header-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [%{"type" => "path", "operator" => "equals", "value" => "/remove-header"}],
        request_transformations: [
          %{"type" => "headers", "remove" => ["x-sensitive-header"]}
        ]
      })

      TestServer.add("/remove-header",
        via: :get,
        to: fn conn ->
          sensitive = Plug.Conn.get_req_header(conn, "x-sensitive-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, "sensitive:#{sensitive || "removed"}")
        end
      )

      {:ok, response, _} = make_request(ctx, :get, "/remove-header",
        headers: [{"x-sensitive-header", "secret-value"}]
      )
      assert response.body == "sensitive:removed",
             "#{ctx.protocol_name}: Sensitive header should be removed"

      cleanup_pipeline(pipeline)
    end

    test "modifies existing header", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "modify-header-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [%{"type" => "path", "operator" => "equals", "value" => "/modify-header"}],
        request_transformations: [
          %{"type" => "headers", "set" => %{"user-agent" => "ProxyModified/1.0"}}
        ]
      })

      TestServer.add("/modify-header",
        via: :get,
        to: fn conn ->
          ua = Plug.Conn.get_req_header(conn, "user-agent") |> List.first()
          Plug.Conn.send_resp(conn, 200, "ua:#{ua}")
        end
      )

      {:ok, response, _} = make_request(ctx, :get, "/modify-header",
        headers: [{"user-agent", "OriginalAgent/1.0"}]
      )
      assert response.body == "ua:ProxyModified/1.0",
             "#{ctx.protocol_name}: User-Agent should be modified"

      cleanup_pipeline(pipeline)
    end
  end

  describe "Pipelines - Response transformations" do
    test "adds response headers", ctx do
      pipeline = create_pipeline(ctx.tenant.id, %{
        name: "response-header-pipeline-#{ctx.protocol}",
        host_pattern: "*",
        conditions: [%{"type" => "path", "operator" => "equals", "value" => "/response-header"}],
        response_transformations: [
          %{"type" => "headers", "add" => %{
            "x-proxy-added" => "yes",
            "x-protocol-used" => ctx.protocol_name
          }}
        ]
      })

      TestServer.add("/response-header",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {:ok, response, _} = make_request(ctx, :get, "/response-header")

      proxy_added = find_header(response.headers, "x-proxy-added")
      protocol_used = find_header(response.headers, "x-protocol-used")

      assert proxy_added == "yes",
             "#{ctx.protocol_name}: x-proxy-added response header should be added"
      assert protocol_used == ctx.protocol_name,
             "#{ctx.protocol_name}: x-protocol-used response header should be added"

      cleanup_pipeline(pipeline)
    end
  end

  # ==========================================================================
  # MOCKS
  # ==========================================================================

  describe "Mocks - Response overrides" do
    test "mock returns configured response instead of upstream", ctx do
      mock = create_mock(ctx.tenant.id, %{
        name: "basic-mock-#{ctx.protocol}",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/mocked-endpoint"}
        },
        status_code: 201,
        response_headers: %{"x-mocked" => "true", "content-type" => "application/json"},
        response_text_body: ~s({"mocked": true, "protocol": "#{ctx.protocol_name}"})
      })

      # Don't even set up TestServer - mock should intercept
      {:ok, response, test_id} = make_request(ctx, :get, "/mocked-endpoint")

      assert response.status == 201,
             "#{ctx.protocol_name}: Mock should return 201"
      assert response.body =~ "mocked",
             "#{ctx.protocol_name}: Mock should return configured body"

      mocked_header = find_header(response.headers, "x-mocked")
      assert mocked_header == "true",
             "#{ctx.protocol_name}: Mock should add response headers"

      # Verify exchange was recorded with mock info
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange != nil
      # Verify inbound protocol (client -> proxy)
      assert exchange.client_protocol == ctx.expected_client_protocol,
             "#{ctx.protocol_name}: client_protocol should be #{ctx.expected_client_protocol}, got #{exchange.client_protocol}"
      # Note: upstream_protocol not checked for mocks since no upstream request is made

      cleanup_mock(mock)
    end

    test "mock matches on method", ctx do
      mock = create_mock(ctx.tenant.id, %{
        name: "method-mock-#{ctx.protocol}",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/method-mock"},
          "2" => %{"type" => "method", "value" => "POST"}
        },
        status_code: 200,
        response_text_body: "mocked-post"
      })

      # POST should be mocked
      {:ok, response, _} = make_request(ctx, :post, "/method-mock", body: "test")
      assert response.body == "mocked-post",
             "#{ctx.protocol_name}: POST should be mocked"

      # GET should go through (we need a real endpoint)
      TestServer.add("/method-mock",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "real-get") end
      )

      {:ok, response2, _} = make_request(ctx, :get, "/method-mock")
      assert response2.body == "real-get",
             "#{ctx.protocol_name}: GET should not be mocked"

      cleanup_mock(mock)
    end

    test "mock matches on request header", ctx do
      mock = create_mock(ctx.tenant.id, %{
        name: "header-mock-#{ctx.protocol}",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "starts_with", "value" => "/header-mock"},
          "2" => %{"type" => "header", "field" => "x-mock-trigger", "operator" => "equals", "value" => "activate"}
        },
        status_code: 200,
        response_text_body: "header-mocked"
      })

      # With trigger header - should be mocked
      {:ok, response, _} = make_request(ctx, :get, "/header-mock",
        headers: [{"x-mock-trigger", "activate"}]
      )
      assert response.body == "header-mocked",
             "#{ctx.protocol_name}: Request with trigger header should be mocked"

      # Without trigger header - should go to upstream
      TestServer.add("/header-mock",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "real-response") end
      )

      {:ok, response2, _} = make_request(ctx, :get, "/header-mock")
      assert response2.body == "real-response",
             "#{ctx.protocol_name}: Request without trigger should not be mocked"

      cleanup_mock(mock)
    end

    test "mock returns different status codes", ctx do
      for status <- [200, 201, 400, 404, 500, 503] do
        mock = create_mock(ctx.tenant.id, %{
          name: "status-#{status}-mock-#{ctx.protocol}",
          conditions: %{
            "1" => %{"type" => "path", "operator" => "equals", "value" => "/status-#{status}-mock"}
          },
          status_code: status,
          response_text_body: "status:#{status}"
        })

        {:ok, response, _} = make_request(ctx, :get, "/status-#{status}-mock")

        assert response.status == status,
               "#{ctx.protocol_name}: Mock should return status #{status}"

        cleanup_mock(mock)
      end
    end
  end

  # ==========================================================================
  # SPIES (Assertions)
  # ==========================================================================

  describe "Spies - Request assertions" do
    test "spy records request and allows passthrough", ctx do
      spy = create_spy(ctx.tenant.id, %{
        name: "basic-spy-#{ctx.protocol}",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/spied-endpoint"}
        },
        assertions: %{
          "status_code" => %{"operator" => "equals", "value" => 200}
        }
      })

      TestServer.add("/spied-endpoint",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "real-response") end
      )

      {:ok, response, test_id} = make_request(ctx, :get, "/spied-endpoint")

      # Spy should allow passthrough
      assert response.status == 200
      assert response.body == "real-response",
             "#{ctx.protocol_name}: Spy should allow request to reach upstream"

      # Verify spy execution was recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange != nil
      # Verify inbound protocol (client -> proxy)
      assert exchange.client_protocol == ctx.expected_client_protocol,
             "#{ctx.protocol_name}: client_protocol should be #{ctx.expected_client_protocol}, got #{exchange.client_protocol}"
      # Verify outbound protocol (proxy -> upstream) - TestServer uses HTTP/1.1
      assert exchange.upstream_protocol == "HTTP/1.1",
             "#{ctx.protocol_name}: upstream_protocol (upstream) should be HTTP/1.1, got #{exchange.upstream_protocol}"

      # Check for spy result headers
      spy_executed = find_header(response.headers, "alternera-proxy-test-executed")
      assert spy_executed == "true",
             "#{ctx.protocol_name}: Spy should add execution header"

      cleanup_spy(spy)
    end

    test "spy with passing response_body assertion sets result=success", ctx do
      spy = create_spy(ctx.tenant.id, %{
        name: "body-pass-spy-#{ctx.protocol}",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/spy-body-pass"}
        },
        assertions: %{
          "enabled" => true,
          "combinator" => "and",
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "a-body-pass",
              "type" => "response_body",
              "operator" => "equals",
              "value" => "exact-body",
              "enabled" => true
            }
          ]
        }
      })

      TestServer.add("/spy-body-pass",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "exact-body") end
      )

      {:ok, response, _} = make_request(ctx, :get, "/spy-body-pass")

      assert response.status == 200
      assert response.body == "exact-body",
             "#{ctx.protocol_name}: upstream body should pass through after spy buffering"

      assert find_header(response.headers, "alternera-proxy-test-executed") == "true",
             "#{ctx.protocol_name}: spy should mark request as executed"

      assert find_header(response.headers, "alternera-proxy-test-result") == "success",
             "#{ctx.protocol_name}: passing body assertion should produce result=success"

      assert find_header(response.headers, "alternera-proxy-test-failure-reason") == nil,
             "#{ctx.protocol_name}: success path should not emit failure-reason"

      cleanup_spy(spy)
    end

    test "spy persists test_executions row linked to http_exchange", ctx do
      spy = create_spy(ctx.tenant.id, %{
        name: "exec-persist-spy-#{ctx.protocol}",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/spy-exec-persist"}
        },
        assertions: %{
          "enabled" => true,
          "combinator" => "and",
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "a-status",
              "type" => "status_code",
              "operator" => "equals",
              "value" => "200",
              "enabled" => true
            }
          ]
        }
      })

      TestServer.add("/spy-exec-persist",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end
      )

      {:ok, _response, test_id} = make_request(ctx, :get, "/spy-exec-persist")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id)
      assert exchange != nil, "#{ctx.protocol_name}: exchange must be recorded"

      execution =
        wait_for_test_execution_by_exchange(exchange.id, ctx.tenant.id)

      assert execution != nil,
             "#{ctx.protocol_name}: test_executions row should be created and linked to the exchange"

      assert execution.test_id == spy.id,
             "#{ctx.protocol_name}: execution.test_id should match the spy"

      assert execution.execution_type == :spy
      assert execution.execution_result == :success
      assert is_map(execution.assertion_results) and map_size(execution.assertion_results) > 0,
             "#{ctx.protocol_name}: execution.assertion_results should be populated"

      cleanup_spy(spy)
    end

    test "spy with failing response_body assertion sets result=failure with reason", ctx do
      spy = create_spy(ctx.tenant.id, %{
        name: "body-fail-spy-#{ctx.protocol}",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/spy-body-fail"}
        },
        assertions: %{
          "enabled" => true,
          "combinator" => "and",
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "a-body-fail",
              "type" => "response_body",
              "operator" => "equals",
              "value" => "this will not match",
              "enabled" => true
            }
          ]
        }
      })

      TestServer.add("/spy-body-fail",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "actual upstream response") end
      )

      {:ok, response, _} = make_request(ctx, :get, "/spy-body-fail")

      assert response.status == 200
      assert response.body == "actual upstream response",
             "#{ctx.protocol_name}: upstream body still passes through under failing spy"

      assert find_header(response.headers, "alternera-proxy-test-executed") == "true",
             "#{ctx.protocol_name}: spy should mark request as executed"

      assert find_header(response.headers, "alternera-proxy-test-result") == "failure",
             "#{ctx.protocol_name}: failing body assertion should produce result=failure"

      assert find_header(response.headers, "alternera-proxy-test-failure-reason") != nil,
             "#{ctx.protocol_name}: failing path must populate failure-reason"

      cleanup_spy(spy)
    end
  end

  # ==========================================================================
  # HELPER FUNCTIONS
  # ==========================================================================

  defp make_request(ctx, method, path, opts \\ []) do
    url = TestServer.url(path)
    body = Keyword.get(opts, :body)
    headers = Keyword.get(opts, :headers, [])

    ProtocolRequestHelper.make_request(
      protocol: ctx.protocol,
      method: method,
      url: url,
      body: body,
      headers: headers,
      timeout: 10_000
    )
  end

  defp wait_for_test_execution_by_exchange(exchange_id, tenant_id, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 3000)
    interval = Keyword.get(opts, :interval, 100)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_test_execution(exchange_id, tenant_id, deadline, interval)
  end

  defp do_wait_for_test_execution(exchange_id, tenant_id, deadline, interval) do
    case AlterneraProxy.Testing.TestExecution
         |> Ash.Query.filter(http_exchange_id == ^exchange_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor_for(exchange_id))
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, [execution | _]} ->
        execution

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          nil
        else
          Process.sleep(interval)
          do_wait_for_test_execution(exchange_id, tenant_id, deadline, interval)
        end
    end
  end

  defp find_header(headers, key) do
    key_lower = String.downcase(key)
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == key_lower, do: v
    end)
  end

  defp create_pipeline(tenant_id, attrs) do
    {:ok, pipeline} =
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id))
      |> Ash.create(authorize?: false, tenant: tenant_id)

    # Invalidate cache on the proxy server via HTTP API
    # This is needed because system tests run in a separate BEAM process
    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(100)

    pipeline
  end

  defp cleanup_pipeline(pipeline) do
    Ash.destroy!(pipeline, authorize?: false, tenant: pipeline.tenant_id)
    # Explicitly invalidate cache on the proxy server since destroy happens in separate process
    SystemTestHelper.invalidate_pipelines_cache(pipeline.tenant_id)
    Process.sleep(50)
    Settings.refresh()
  end

  defp create_mock(tenant_id, attrs) do
    {:ok, mock} =
      AlterneraProxy.Testing.Test
      |> Ash.Changeset.for_create(:create, Map.merge(attrs, %{
        tenant_id: tenant_id,
        type: :mock,
        enabled: true
      }))
      |> Ash.create(authorize?: false, tenant: tenant_id)

    # Invalidate cache on the proxy server via HTTP API
    # This is needed because system tests run in a separate BEAM process
    SystemTestHelper.invalidate_tests_cache(tenant_id)
    Process.sleep(100)

    mock
  end

  defp cleanup_mock(mock) do
    Ash.destroy!(mock, authorize?: false, tenant: mock.tenant_id)
    Settings.refresh()
  end

  defp create_spy(tenant_id, attrs) do
    {:ok, spy} =
      AlterneraProxy.Testing.Test
      |> Ash.Changeset.for_create(:create, Map.merge(attrs, %{
        tenant_id: tenant_id,
        type: :spy,
        enabled: true,
        # status_code is required even for spies (passthrough) - use 200 as placeholder
        status_code: 200
      }))
      |> Ash.create(authorize?: false, tenant: tenant_id)

    # Invalidate cache on the proxy server via HTTP API
    # This is needed because system tests run in a separate BEAM process
    SystemTestHelper.invalidate_tests_cache(tenant_id)
    Process.sleep(100)

    spy
  end

  defp cleanup_spy(spy) do
    Ash.destroy!(spy, authorize?: false, tenant: spy.tenant_id)
    Settings.refresh()
  end

  @pipeline_name_fragments ~w(http1 h2c -pipeline- exact-path prefix- regex- method- header-
                          add-headers remove-header modify-header response-header)
  @test_name_fragments ~w(http1 h2c mock spy test-)

  defp cleanup_test_artifacts(tenant_id) do
    pipelines = filter_artifacts_by_name(AlterneraProxy.Pipelines.Pipeline, tenant_id, @pipeline_name_fragments)
    Enum.each(pipelines, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))

    tests = filter_artifacts_by_name(AlterneraProxy.Testing.Test, tenant_id, @test_name_fragments)
    Enum.each(tests, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))

    if pipelines != [], do: SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    if tests != [], do: SystemTestHelper.invalidate_tests_cache(tenant_id)

    Process.sleep(100)
  rescue
    e ->
      Logger.warning("Cleanup failed: #{inspect(e)}")
      :ok
  end

  defp filter_artifacts_by_name(resource, tenant_id, fragments) do
    resource
    |> Ash.Query.filter(tenant_id: tenant_id)
    |> Ash.read!(authorize?: false, tenant: tenant_id)
    |> Enum.filter(fn artifact ->
      name = artifact.name || ""
      Enum.any?(fragments, &String.contains?(name, &1))
    end)
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
