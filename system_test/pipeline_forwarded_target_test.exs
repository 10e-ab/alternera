# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineForwardedTargetTest do
  @moduledoc """
  `http_exchanges.forwarded_url` and `forwarded_host` through the live
  proxy: an exchange records the client's URL in `url`, and, only when a
  pipeline moved the request, where it was actually sent.

    1. HTTP/1.1, `rewrite_host` from a dead localhost port to the
       TestServer: `url` is the client's, `forwarded_url` the TestServer's,
       `forwarded_host` its `host:port`.
    2. HTTP/1.1, a `rewrite` (new path): `forwarded_url` carries the new
       path; the Host is unchanged, so `forwarded_host` is nil.
    3. HTTP/2 over a CONNECT-MITM tunnel (ALPN h2), `rewrite_host` from a
       dead port to an HTTPS TestServer: both are recorded.
    4. A headers-only pipeline: the request is not moved, both nil.
    5. A `rewrite_host` pipeline plus a mock matching the request: the mock
       answers, nothing is forwarded, both nil.

  Pipelines are named `Test: Forwarded …` and mocks `Test: Forwarded mock …`;
  both are swept on entry and exit. The tenant settings this file changes
  (inbound protocols, `ssl_skip_verification_hostnames`) are restored on
  exit. A tenant in compiled mode is recompiled after every pipeline change
  so it keeps its mode.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_forwarded_target_test.exs
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @name_prefix "Test: Forwarded"
  @restored_settings [
    :allowed_inbound_protocols,
    :inbound_protocol_preference,
    :ssl_skip_verification_hostnames
  ]

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    original = Map.take(tenant, @restored_settings)

    {:ok, mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)
    compiled? = String.starts_with?(mode, "compiled")

    sweep(tenant.id, api_key, compiled?)

    on_exit(fn ->
      sweep(tenant.id, api_key, compiled?)

      case SystemTestHelper.update_tenant_via_api(tenant.id, original) do
        {:ok, _} -> :ok
        {:error, error} -> Logger.error("Failed to restore tenant settings: #{inspect(error)}")
      end
    end)

    {:ok, tenant: tenant, api_key: api_key, compiled?: compiled?}
  end

  test "1. HTTP/1.1 rewrite_host records the upstream URL and Host", ctx do
    {:ok, _} = TestServer.start(scheme: :http)
    %URI{port: ts_port} = URI.parse(TestServer.url("/"))
    dead_port = unused_port()

    pipeline_id =
      create_pipeline!(ctx, "h1 host", "/fwd-h1-host", [
        rewrite([%{"type" => "rewrite_host", "target_host" => "localhost:#{ts_port}"}])
      ])

    TestServer.add("/fwd-h1-host", via: :get, to: &Plug.Conn.send_resp(&1, 200, "h1-host"))

    {response, test_id} =
      SystemTestHelper.make_proxy_request(to: "http://localhost:#{dead_port}/fwd-h1-host?x=1")

    assert response.status == 200,
           "rewrite_host must reach the TestServer, got #{response.status}"

    assert response.body == "h1-host"

    exchange = recorded!(ctx.tenant.id, test_id)
    assert pipeline_id in (exchange.applied_pipeline_ids || [])

    assert_target(exchange.url, "localhost", dead_port, "/fwd-h1-host", "x=1", "url")

    assert_target(
      exchange.forwarded_url,
      "localhost",
      ts_port,
      "/fwd-h1-host",
      "x=1",
      "forwarded_url"
    )

    assert exchange.forwarded_host == "localhost:#{ts_port}"
  end

  test "2. HTTP/1.1 path rewrite records the new path and no forwarded Host", ctx do
    {:ok, _} = TestServer.start(scheme: :http)
    %URI{port: ts_port} = URI.parse(TestServer.url("/"))

    pipeline_id =
      create_pipeline!(ctx, "h1 path", "/fwd-h1-path", [
        rewrite([%{"type" => "rewrite", "new_path" => "/fwd-h1-path-dest"}])
      ])

    TestServer.add("/fwd-h1-path-dest", via: :get, to: &Plug.Conn.send_resp(&1, 200, "h1-path"))

    {response, test_id} =
      SystemTestHelper.make_proxy_request(to: TestServer.url("/fwd-h1-path/src"))

    assert response.status == 200,
           "the path rewrite must reach the TestServer, got #{response.status}"

    assert response.body == "h1-path"

    exchange = recorded!(ctx.tenant.id, test_id)
    assert pipeline_id in (exchange.applied_pipeline_ids || [])

    assert_target(exchange.url, "localhost", ts_port, "/fwd-h1-path/src", nil, "url")

    assert_target(
      exchange.forwarded_url,
      "localhost",
      ts_port,
      "/fwd-h1-path-dest",
      nil,
      "forwarded_url"
    )

    assert exchange.forwarded_host == nil,
           "a path rewrite does not change the Host, got #{inspect(exchange.forwarded_host)}"
  end

  test "3. HTTP/2 rewrite_host records the upstream URL and Host", ctx do
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(ctx.tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(ctx.tenant, ["localhost"])
    Process.sleep(500)

    {:ok, _} =
      TestServer.start(scheme: :https, http_server: {TestServer.HTTPServer.Bandit, []})

    %URI{port: ts_port} = URI.parse(TestServer.url("/"))
    dead_port = unused_port()

    pipeline_id =
      create_pipeline!(ctx, "h2 host", "/fwd-h2-host", [
        rewrite([%{"type" => "rewrite_host", "target_host" => "localhost:#{ts_port}"}])
      ])

    TestServer.add("/fwd-h2-host", via: :get, to: &Plug.Conn.send_resp(&1, 200, "h2-host"))

    {:ok, response, test_id} =
      ProtocolRequestHelper.make_request(
        protocol: :http2,
        url: "https://localhost:#{dead_port}/fwd-h2-host?y=2"
      )

    assert response.protocol == :http2,
           "the client must speak h2, got #{inspect(response.protocol)}"

    assert response.status == 200,
           "rewrite_host must reach the TestServer, got #{response.status}"

    assert response.body == "h2-host"

    exchange = recorded!(ctx.tenant.id, test_id)
    assert pipeline_id in (exchange.applied_pipeline_ids || [])

    assert_target(exchange.url, "localhost", dead_port, "/fwd-h2-host", "y=2", "url")

    assert_target(
      exchange.forwarded_url,
      "localhost",
      ts_port,
      "/fwd-h2-host",
      "y=2",
      "forwarded_url"
    )

    assert URI.parse(exchange.forwarded_url).scheme == "https"
    assert exchange.forwarded_host == "localhost:#{ts_port}"
  end

  test "4. a headers-only pipeline records neither", ctx do
    {:ok, _} = TestServer.start(scheme: :http)
    parent = self()

    pipeline_id =
      create_pipeline!(ctx, "headers", "/fwd-headers", [
        rewrite([%{"type" => "headers", "add" => %{"X-Fwd-Added" => "yes"}}])
      ])

    TestServer.add("/fwd-headers",
      via: :get,
      to: fn conn ->
        send(parent, {:added, Plug.Conn.get_req_header(conn, "x-fwd-added")})
        Plug.Conn.send_resp(conn, 200, "headers")
      end
    )

    {response, test_id} = SystemTestHelper.make_proxy_request(to: TestServer.url("/fwd-headers"))

    assert response.status == 200
    assert_receive {:added, ["yes"]}, 5_000

    exchange = recorded!(ctx.tenant.id, test_id)
    assert pipeline_id in (exchange.applied_pipeline_ids || [])
    assert exchange.forwarded_url == nil, "got #{inspect(exchange.forwarded_url)}"
    assert exchange.forwarded_host == nil, "got #{inspect(exchange.forwarded_host)}"
  end

  test "5. a mock answering a moved request records neither", ctx do
    %URI{port: target_port} = URI.parse("http://localhost:#{unused_port()}")
    dead_port = unused_port()
    mock_body = "forwarded-target mock"

    create_pipeline!(ctx, "mock host", "/fwd-mock", [
      rewrite([%{"type" => "rewrite_host", "target_host" => "localhost:#{target_port}"}])
    ])

    create_mock!(ctx, %{
      name: "#{@name_prefix} mock",
      conditions: %{
        "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/fwd-mock"}
      },
      status_code: 200,
      response_text_body: mock_body,
      response_headers: %{"content-type" => "text/plain"}
    })

    {response, test_id} =
      SystemTestHelper.make_proxy_request(to: "http://localhost:#{dead_port}/fwd-mock")

    assert response.status == 200, "the mock must answer, got #{response.status}"
    assert response.body == mock_body

    exchange = recorded!(ctx.tenant.id, test_id)
    assert_target(exchange.url, "localhost", dead_port, "/fwd-mock", nil, "url")
    assert exchange.forwarded_url == nil, "got #{inspect(exchange.forwarded_url)}"
    assert exchange.forwarded_host == nil, "got #{inspect(exchange.forwarded_host)}"
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  # The test-exchanges API maps a fixed field list that does not carry the
  # forwarded columns, so the row is read again from the database by id.
  defp recorded!(tenant_id, test_id) do
    found = SystemTestHelper.wait_for_exchange_by_test_id(tenant_id, test_id, timeout: 5_000)
    assert found != nil, "exchange #{test_id} was not recorded"

    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id and id == ^found.id)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, [exchange]} -> exchange
      other -> flunk("failed to read exchange #{found.id}: #{inspect(other)}")
    end
  end

  defp assert_target(url, host, port, path, query, label) do
    assert is_binary(url), "#{label} must be recorded, got #{inspect(url)}"
    uri = URI.parse(url)

    assert {uri.host, uri.port, uri.path, uri.query} == {host, port, path, query},
           "#{label}: expected #{host}:#{port}#{path}?#{query}, got #{url}"
  end

  defp rewrite(rewrites),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"direction" => "request", "rewrites" => rewrites}
    }

  defp create_pipeline!(ctx, name, path_prefix, steps) do
    attrs = %{
      name: "#{@name_prefix} #{name}",
      enabled: true,
      host_pattern: "^localhost.*$",
      priority: 1,
      tenant_id: ctx.tenant.id,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => path_prefix}],
      steps: steps
    }

    url = "#{@phoenix_base_url}/tenants/#{ctx.tenant.id}/pipelines"
    body = Jason.encode!(%{data: %{type: "pipeline", attributes: attrs}})

    id =
      case Req.post(url, body: body, headers: auth_headers(ctx.api_key), retry: false) do
        {:ok, %{status: status, body: resp}} when status in [200, 201] ->
          get_in(resp, ["data", "id"])

        other ->
          flunk("failed to create pipeline #{attrs.name}: #{inspect(other)}")
      end

    propagate(ctx.tenant.id, ctx.compiled?)
    id
  end

  defp create_mock!(ctx, attrs) do
    attrs =
      Map.merge(
        %{tenant_id: ctx.tenant.id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    url = "#{@phoenix_base_url}/tenants/#{ctx.tenant.id}/tests"
    body = Jason.encode!(%{data: %{type: "test", attributes: attrs}})

    case Req.post(url, body: body, headers: auth_headers(ctx.api_key), retry: false) do
      {:ok, %{status: status, body: resp}} when status in [200, 201] ->
        SystemTestHelper.invalidate_tests_cache(ctx.tenant.id)
        Process.sleep(400)
        get_in(resp, ["data", "id"])

      other ->
        flunk("failed to create mock #{attrs.name}: #{inspect(other)}")
    end
  end

  defp propagate(tenant_id, compiled?) do
    if compiled? do
      case SystemTestHelper.compile_and_activate_pipelines(tenant_id) do
        {:ok, _} -> :ok
        {:error, reason} -> raise "failed to recompile pipelines: #{inspect(reason)}"
      end
    end

    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(400)
  end

  defp sweep(tenant_id, api_key, compiled?) do
    deleted_pipelines = sweep_named(tenant_id, api_key, "pipelines")
    deleted_mocks = sweep_named(tenant_id, api_key, "tests")

    if deleted_pipelines > 0, do: propagate(tenant_id, compiled?)
    if deleted_mocks > 0, do: SystemTestHelper.invalidate_tests_cache(tenant_id)
  end

  defp sweep_named(tenant_id, api_key, collection) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/#{collection}"

    case Req.get(url, headers: auth_headers(api_key), retry: false) do
      {:ok, %{status: 200, body: body}} ->
        (body["data"] || [])
        |> Enum.filter(
          &String.starts_with?(get_in(&1, ["attributes", "name"]) || "", @name_prefix)
        )
        |> Enum.map(fn item ->
          case Req.delete("#{url}/#{item["id"]}", headers: auth_headers(api_key), retry: false) do
            {:ok, %{status: s}} when s in [200, 204, 404] ->
              :ok

            other ->
              Logger.error("Failed to delete #{collection} #{item["id"]}: #{inspect(other)}")
          end
        end)
        |> length()

      other ->
        Logger.error("Failed to list #{collection} for cleanup: #{inspect(other)}")
        0
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp unused_port do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    port
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
