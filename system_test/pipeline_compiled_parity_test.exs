# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineCompiledParityTest do
  @moduledoc """
  Compiled and interpreted pipeline evaluation produce the same result end
  to end, through the live proxy.

  Each scenario creates its pipelines, sends one request with the tenant in
  interpreted mode and captures what the upstream (TestServer) received —
  method, path, query string, `Host`, headers, body — and what the client
  got back — status, headers, body. It then compiles and activates the
  tenant's pipelines, sends the identical request in compiled mode and
  captures the same. The two captures must be equal, the transformation
  must visibly have happened (so the parity cannot hold trivially), and the
  recorded exchanges must name their evaluation mode and the same applied
  pipelines.

  Per-request values (`x-test-request-id`, `date`, request ids) are dropped
  from the captures. Pipelines are named `Test: Parity …` and swept on entry
  and exit; the tenant's evaluation mode and `body_transformations_enabled`
  are restored on exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_compiled_parity_test.exs
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @name_prefix "Test: Parity"

  # Implementation when a pipeline names none: the site's upstream answers
  # and the matched set ends (what an omitted `continue` meant before the
  # sections). `@continue_step` goes on to the next matched pipeline.
  @upstream_step %{"plugin" => "upstream", "settings" => %{}}
  @continue_step %{"plugin" => "continue", "settings" => %{}}

  # Values that differ per request by design, never by evaluation mode.
  @volatile_headers ~w(x-test-request-id x-request-id date proxy-authorization traceparent tracestate)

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

    {:ok, initial_mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)
    initially_compiled? = String.starts_with?(initial_mode, "compiled")

    cleanup_parity_pipelines(tenant.id, api_key)

    on_exit(fn ->
      cleanup_parity_pipelines(tenant.id, api_key)

      if initially_compiled? do
        case SystemTestHelper.compile_and_activate_pipelines(tenant.id) do
          {:ok, _} -> :ok
          {:error, reason} -> Logger.error("Failed to restore compiled mode: #{inspect(reason)}")
        end
      else
        SystemTestHelper.deactivate_compiled_mode(tenant.id)
      end

      SystemTestHelper.invalidate_pipelines_cache(tenant.id)
    end)

    {:ok, tenant: tenant, api_key: api_key}
  end

  setup %{tenant: tenant, api_key: api_key} do
    {:ok, _pid} = TestServer.start(scheme: :http)

    cleanup_parity_pipelines(tenant.id, api_key)
    use_interpreted(tenant.id)

    on_exit(fn ->
      cleanup_parity_pipelines(tenant.id, api_key)
      SystemTestHelper.deactivate_compiled_mode(tenant.id)
    end)

    :ok
  end

  # ── scenarios ──────────────────────────────────────────────────────────

  test "1. request header add, modify and remove", %{tenant: tenant, api_key: api_key} do
    ids =
      create_pipelines!(tenant.id, api_key, [
        pipeline("headers", "/parity-headers",
          before: [
            rewrite([
              %{
                "type" => "headers",
                "add" => %{"X-Parity-Added" => "added"},
                "modify" => %{"X-Parity-Modify" => "modified"},
                "remove" => ["X-Parity-Remove"]
              }
            ])
          ]
        )
      ])

    request = fn ->
      [
        to: TestServer.url("/parity-headers"),
        headers: [{"x-parity-modify", "original"}, {"x-parity-remove", "gone"}]
      ]
    end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-headers")] end)

    assert_parity(interpreted, compiled)

    [up] = interpreted.upstream
    assert header(up, "x-parity-added") == "added"
    assert header(up, "x-parity-modify") == "modified"
    assert header(up, "x-parity-remove") == nil

    assert_recorded(interpreted, compiled, ids)
  end

  test "2. path rewrite plus query add and remove", %{tenant: tenant, api_key: api_key} do
    ids =
      create_pipelines!(tenant.id, api_key, [
        pipeline("path and query", "/parity-path",
          before: [
            rewrite([
              %{"type" => "query", "add" => %{"added" => "yes"}, "remove" => ["drop"]},
              %{"type" => "rewrite", "new_path" => "/parity-path-dest"}
            ])
          ]
        )
      ])

    request = fn -> [to: TestServer.url("/parity-path/src?keep=1&drop=2")] end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-path-dest")] end)

    assert_parity(interpreted, compiled)

    [up] = interpreted.upstream
    assert up.path == "/parity-path-dest"
    query = URI.decode_query(up.query)
    assert query["keep"] == "1"
    assert query["added"] == "yes"
    refute Map.has_key?(query, "drop")

    assert_recorded(interpreted, compiled, ids)
  end

  test "3. host rewrite to the TestServer", %{tenant: tenant, api_key: api_key} do
    # Same shape as streaming_pipeline_host_rewrite_tls_test.exs: the request
    # is addressed to a dead localhost port and the pipeline rewrites the
    # upstream to the live TestServer, so only a working rewrite reaches it.
    %URI{port: ts_port} = URI.parse(TestServer.url("/"))
    dead_port = unused_port()

    ids =
      create_pipelines!(tenant.id, api_key, [
        pipeline("host", "/parity-host",
          before: [
            rewrite([
              %{"type" => "rewrite_host", "target_host" => "localhost:#{ts_port}"}
            ])
          ]
        )
      ])

    request = fn -> [to: "http://localhost:#{dead_port}/parity-host?x=1"] end

    {interpreted, compiled} = run_both(tenant.id, request, fn -> [upstream("/parity-host")] end)

    assert_parity(interpreted, compiled)

    assert interpreted.client.status == 200
    [up] = interpreted.upstream
    assert up.path == "/parity-host"
    assert up.query == "x=1"

    assert_recorded(interpreted, compiled, ids)
  end

  test "4. URL rewrite to a different path and query", %{tenant: tenant, api_key: api_key} do
    target = TestServer.url("/parity-url-dest?via=rewrite")

    ids =
      create_pipelines!(tenant.id, api_key, [
        pipeline("url", "/parity-url",
          before: [
            rewrite([%{"type" => "rewrite_url", "target_url" => target}])
          ]
        )
      ])

    request = fn -> [to: TestServer.url("/parity-url/old?page=2")] end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-url-dest")] end)

    assert_parity(interpreted, compiled)

    %URI{host: host, port: port} = URI.parse(target)
    [up] = interpreted.upstream
    assert up.path == "/parity-url-dest"
    assert up.query == "via=rewrite"
    assert up.host == "#{host}:#{port}"

    assert_recorded(interpreted, compiled, ids)
  end

  test "5. response header set and remove", %{tenant: tenant, api_key: api_key} do
    ids =
      create_pipelines!(tenant.id, api_key, [
        pipeline("response headers", "/parity-resp-headers",
          after: [
            rewrite([
              %{
                "type" => "headers",
                "set" => %{"X-Parity-Resp" => "set"},
                "remove" => ["X-Server-Internal"]
              }
            ])
          ]
        )
      ])

    responder = fn conn ->
      conn
      |> Plug.Conn.put_resp_header("x-server-internal", "secret")
      |> Plug.Conn.put_resp_header("x-upstream-kept", "kept")
      |> Plug.Conn.send_resp(200, "resp-headers")
    end

    request = fn -> [to: TestServer.url("/parity-resp-headers")] end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-resp-headers", responder)] end)

    assert_parity(interpreted, compiled)

    client = interpreted.client
    assert client.status == 200
    assert client.body == "resp-headers"
    assert header(client, "x-parity-resp") == "set"
    assert header(client, "x-server-internal") == nil
    assert header(client, "x-upstream-kept") == "kept"

    assert_recorded(interpreted, compiled, ids)
  end

  test "6. response body Transform json_set", %{tenant: tenant, api_key: api_key} do
    original = SystemTestHelper.get_system_test_tenant().body_transformations_enabled

    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{body_transformations_enabled: true})

    on_exit(fn ->
      case SystemTestHelper.update_tenant_via_api(tenant.id, %{
             body_transformations_enabled: original
           }) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Logger.error("Failed to restore body_transformations_enabled: #{inspect(e)}")
      end
    end)

    Process.sleep(200)

    ids =
      create_pipelines!(tenant.id, api_key, [
        pipeline("response json_set", "/parity-json",
          after: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "actions" => [%{"action" => "json_set", "field" => "added", "value" => ~s("yes")}]
              }
            }
          ]
        )
      ])

    responder = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"a":1}))
    end

    request = fn -> [to: TestServer.url("/parity-json")] end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-json", responder)] end)

    assert_parity(interpreted, compiled)

    assert interpreted.client.status == 200
    assert Jason.decode!(interpreted.client.body) == %{"a" => 1, "added" => "yes"}

    assert_recorded(interpreted, compiled, ids)
  end

  test "7. continue cascade: the second matches on a header the first added; the third does not",
       %{tenant: tenant, api_key: api_key} do
    path_cond = path_condition("/parity-cascade")

    ids =
      create_pipelines!(tenant.id, api_key, [
        %{
          name: "#{@name_prefix} cascade 1",
          enabled: true,
          host_pattern: "localhost",
          priority: 1,
          implementation: [@continue_step],
          conditions: [path_cond],
          before: [
            rewrite([%{"type" => "headers", "add" => %{"X-Cascade-Stage" => "one"}}])
          ]
        },
        %{
          name: "#{@name_prefix} cascade 2",
          enabled: true,
          host_pattern: "localhost",
          priority: 2,
          implementation: [@continue_step],
          conditions: [
            path_cond,
            %{
              "type" => "header",
              "field" => "x-cascade-stage",
              "operator" => "equals",
              "value" => "one"
            }
          ],
          before: [
            rewrite([%{"type" => "headers", "add" => %{"X-Cascade-Second" => "two"}}])
          ]
        },
        %{
          name: "#{@name_prefix} cascade 3",
          enabled: true,
          host_pattern: "localhost",
          priority: 3,
          implementation: [@continue_step],
          conditions: [
            path_cond,
            %{
              "type" => "header",
              "field" => "x-cascade-stage",
              "operator" => "equals",
              "value" => "three"
            }
          ],
          before: [
            rewrite([%{"type" => "headers", "add" => %{"X-Cascade-Third" => "three"}}])
          ]
        }
      ])

    [p1, p2, p3] = ids

    request = fn -> [to: TestServer.url("/parity-cascade")] end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-cascade")] end)

    assert_parity(interpreted, compiled)

    [up] = interpreted.upstream
    assert header(up, "x-cascade-stage") == "one"
    assert header(up, "x-cascade-second") == "two"
    assert header(up, "x-cascade-third") == nil

    assert p1 in interpreted.applied_pipeline_ids
    assert p2 in interpreted.applied_pipeline_ids
    refute p3 in interpreted.applied_pipeline_ids

    assert_recorded(interpreted, compiled, [p1, p2])
  end

  test "8. a pipeline whose conditions do not match applies nothing", %{
    tenant: tenant,
    api_key: api_key
  } do
    [pid] =
      create_pipelines!(tenant.id, api_key, [
        pipeline("no match", "/parity-nomatch-never",
          before: [
            rewrite([%{"type" => "headers", "add" => %{"X-Parity-Nomatch" => "applied"}}])
          ]
        )
      ])

    request = fn -> [to: TestServer.url("/parity-nomatch")] end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-nomatch")] end)

    assert_parity(interpreted, compiled)

    [up] = interpreted.upstream
    assert up.path == "/parity-nomatch"
    assert header(up, "x-parity-nomatch") == nil
    refute pid in interpreted.applied_pipeline_ids

    assert interpreted.mode == :interpreted
    assert compiled.mode == :compiled
    assert interpreted.applied_pipeline_ids == compiled.applied_pipeline_ids
  end

  test "9. Configuration step timeout_ms is applied in both modes", %{
    tenant: tenant,
    api_key: api_key
  } do
    attrs =
      pipeline("configuration", "/parity-config",
        before: [
          %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 5_000}},
          rewrite([%{"type" => "headers", "add" => %{"X-Parity-Config" => "yes"}}])
        ]
      )

    case create_pipeline(tenant.id, attrs, api_key) do
      {:error, body} ->
        if inspect(body) =~ "licence" do
          Logger.warning(
            "SKIPPED scenario 9: the proxy under test does not license the Configuration plugin " <>
              "(pipeline creation refused: #{inspect(body)})"
          )
        else
          flunk("failed to create configuration pipeline: #{inspect(body)}")
        end

      {:ok, %{id: pid}} ->
        propagate(tenant.id)

        request = fn -> [to: TestServer.url("/parity-config")] end

        {interpreted, compiled} =
          run_both(tenant.id, request, fn -> [upstream("/parity-config")] end)

        assert_parity(interpreted, compiled)
        [up] = interpreted.upstream
        assert header(up, "x-parity-config") == "yes"
        assert_recorded(interpreted, compiled, [pid])

        i_step = configuration_step(tenant.id, pid, interpreted.exchange_id)
        c_step = configuration_step(tenant.id, pid, compiled.exchange_id)

        if i_step["outcome"] == "unlicensed" and c_step["outcome"] == "unlicensed" do
          Logger.warning(
            "SKIPPED scenario 9 step assertion: both modes recorded the configuration step " <>
              "as unlicensed (unlicensed proxy)"
          )
        else
          assert i_step == c_step,
                 "configuration step differs between modes:\n" <>
                   "interpreted: #{inspect(i_step)}\ncompiled:    #{inspect(c_step)}"

          assert i_step["outcome"] == "applied", "interpreted step: #{inspect(i_step)}"
          assert get_in(i_step, ["summary", "overrides"]) == %{"timeout_ms" => 5_000}
        end
    end
  end

  test "10. disabled steps do not run and are recorded as disabled in both modes", %{
    tenant: tenant,
    api_key: api_key
  } do
    ids =
      create_pipelines!(tenant.id, api_key, [
        # The enabled On send step makes the response phase run: a
        # section holding only disabled steps asks for no phase and records
        # nothing.
        pipeline("disabled steps", "/parity-disabled",
          before: [
            [%{"type" => "headers", "add" => %{"X-Parity-Disabled" => "ran"}}]
            |> rewrite()
            |> Map.put("id", "off-request")
            |> Map.put("enabled", false),
            [%{"type" => "headers", "add" => %{"X-Parity-Enabled" => "ran"}}]
            |> rewrite()
            |> Map.put("id", "on-request")
          ],
          after: [
            [%{"type" => "headers", "set" => %{"X-Parity-Disabled-Resp" => "ran"}}]
            |> rewrite()
            |> Map.put("id", "off-response")
            |> Map.put("enabled", false),
            [%{"type" => "headers", "set" => %{"X-Parity-Enabled-Resp" => "ran"}}]
            |> rewrite()
            |> Map.put("id", "on-response")
          ]
        )
      ])

    request = fn -> [to: TestServer.url("/parity-disabled")] end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-disabled")] end)

    assert_parity(interpreted, compiled)

    [up] = interpreted.upstream
    assert header(up, "x-parity-enabled") == "ran"
    assert header(up, "x-parity-disabled") == nil
    assert header(interpreted.client, "x-parity-disabled-resp") == nil
    assert header(interpreted.client, "x-parity-enabled-resp") == "ran"

    assert_recorded(interpreted, compiled, ids)

    [pid] = ids
    i_steps = recorded_steps(tenant.id, pid, interpreted.exchange_id)
    c_steps = recorded_steps(tenant.id, pid, compiled.exchange_id)

    outcomes = fn steps -> Enum.map(steps, &{&1["id"], &1["outcome"]}) end

    assert outcomes.(i_steps) == [
             {"off-request", "disabled"},
             {"on-request", "applied"},
             # The Upstream step `create_pipeline/3` puts in Implementation.
             {"upstream-1", "applied"},
             {"off-response", "disabled"},
             {"on-response", "applied"}
           ],
           "interpreted steps: #{inspect(i_steps)}"

    assert outcomes.(c_steps) == outcomes.(i_steps),
           "PARITY: recorded steps differ\ninterpreted: #{inspect(i_steps)}\n" <>
             "compiled:    #{inspect(c_steps)}"
  end

  # 042: sources, targets and variables. A request header becomes a
  # variable, a Script joins the query and the variable into a request
  # header, a response body field becomes a response header, and a
  # Rewrite reads the variable on the response.
  test "11. sources, targets and variables across both phases", %{
    tenant: tenant,
    api_key: api_key
  } do
    original = SystemTestHelper.get_system_test_tenant().body_transformations_enabled

    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{body_transformations_enabled: true})

    on_exit(fn ->
      case SystemTestHelper.update_tenant_via_api(tenant.id, %{
             body_transformations_enabled: original
           }) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Logger.error("Failed to restore body_transformations_enabled: #{inspect(e)}")
      end
    end)

    Process.sleep(200)

    ids =
      create_pipelines!(tenant.id, api_key, [
        pipeline("sources and targets", "/parity-locations",
          before: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "source" => %{"in" => "request_headers", "name" => "x-parity-user"},
                "target" => %{"in" => "vars", "name" => "user"}
              }
            },
            %{
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => "return req.query.q .. ':' .. vars.user",
                "target" => %{"in" => "request_headers", "name" => "X-Parity-Joined"}
              }
            }
          ],
          after: [
            %{
              "plugin" => "transform",
              "settings" => %{
                "source" => %{"in" => "response_body", "path" => "id"},
                "target" => %{"in" => "response_headers", "name" => "X-Parity-Id"}
              }
            },
            rewrite([%{"type" => "headers", "set" => %{"X-Parity-User" => "${var.user}"}}])
          ]
        )
      ])

    responder = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"id":"r-9"}))
    end

    request = fn ->
      [
        to: TestServer.url("/parity-locations?q=1"),
        headers: [{"x-parity-user", "ann"}]
      ]
    end

    {interpreted, compiled} =
      run_both(tenant.id, request, fn -> [upstream("/parity-locations", responder)] end)

    assert_parity(interpreted, compiled)

    [up] = interpreted.upstream
    assert header(up, "x-parity-joined") == "1:ann"

    client = interpreted.client
    assert client.status == 200
    assert client.body == ~s({"id":"r-9"})
    assert header(client, "x-parity-id") == "r-9"
    assert header(client, "x-parity-user") == "ann"

    assert_recorded(interpreted, compiled, ids)
  end

  # ── runner ─────────────────────────────────────────────────────────────

  # Runs the request once interpreted, then compiles + activates and runs it
  # again. `request` and `routes` are functions so each run gets fresh
  # TestServer routes (a route answers once).
  defp run_both(tenant_id, request, routes) do
    interpreted = run_once(tenant_id, :interpreted, request, routes)

    case SystemTestHelper.compile_and_activate_pipelines(tenant_id,
           compiler_options: %{record_execution: true}
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> flunk("compile_and_activate failed: #{inspect(reason)}")
    end

    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(300)
    {:ok, mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant_id)
    assert String.starts_with?(mode, "compiled"), "expected compiled mode, got #{inspect(mode)}"

    compiled = run_once(tenant_id, :compiled, request, routes)
    {interpreted, compiled}
  end

  defp run_once(tenant_id, label, request, routes) do
    route_paths = routes.()
    {response, test_id} = SystemTestHelper.make_proxy_request(request.())

    upstream =
      Enum.map(route_paths, fn path ->
        receive do
          {:parity_upstream, ^path, capture} -> capture
        after
          5_000 -> {:not_reached, path}
        end
      end)

    exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant_id, test_id)
    assert exchange != nil, "#{label}: exchange #{test_id} was not recorded"

    %{
      label: label,
      upstream: upstream,
      client: %{
        status: response.status,
        headers: normalize_headers(response.headers),
        body: response.body
      },
      mode: exchange.pipeline_evaluation_mode,
      applied_pipeline_ids: exchange.applied_pipeline_ids || [],
      exchange_id: exchange.id
    }
  end

  # Registers a capturing TestServer route; returns its path.
  defp upstream(path, responder \\ &Plug.Conn.send_resp(&1, 200, "ok")) do
    parent = self()

    TestServer.add(path,
      to: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        headers = normalize_headers(conn.req_headers)

        capture = %{
          method: conn.method,
          path: conn.request_path,
          query: conn.query_string,
          host: header(%{headers: headers}, "host"),
          headers: headers,
          body: body
        }

        send(parent, {:parity_upstream, path, capture})
        responder.(conn)
      end
    )

    path
  end

  defp normalize_headers(headers) do
    headers
    |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)
    |> Enum.reject(fn {k, _} -> k in @volatile_headers end)
    |> Enum.sort()
  end

  defp header(%{headers: headers}, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  # ── assertions ─────────────────────────────────────────────────────────

  defp assert_parity(interpreted, compiled) do
    Enum.each(interpreted.upstream ++ compiled.upstream, fn
      {:not_reached, path} -> flunk("upstream route #{path} was not reached")
      _ -> :ok
    end)

    assert interpreted.upstream == compiled.upstream,
           "PARITY: upstream received different requests\n" <>
             "interpreted: #{inspect(interpreted.upstream, pretty: true)}\n" <>
             "compiled:    #{inspect(compiled.upstream, pretty: true)}"

    assert interpreted.client == compiled.client,
           "PARITY: client received different responses\n" <>
             "interpreted: #{inspect(interpreted.client, pretty: true)}\n" <>
             "compiled:    #{inspect(compiled.client, pretty: true)}"
  end

  defp assert_recorded(interpreted, compiled, expected_ids) do
    assert interpreted.mode == :interpreted,
           "interpreted run recorded mode #{inspect(interpreted.mode)}"

    assert compiled.mode == :compiled, "compiled run recorded mode #{inspect(compiled.mode)}"

    assert interpreted.applied_pipeline_ids == compiled.applied_pipeline_ids,
           "PARITY: applied_pipeline_ids differ\ninterpreted: " <>
             "#{inspect(interpreted.applied_pipeline_ids)}\ncompiled:    " <>
             inspect(compiled.applied_pipeline_ids)

    Enum.each(expected_ids, fn id ->
      assert id in interpreted.applied_pipeline_ids,
             "pipeline #{id} not in #{inspect(interpreted.applied_pipeline_ids)}"
    end)
  end

  # The `summary.steps` of the pipeline's execution on the exchange.
  defp recorded_steps(tenant_id, pipeline_id, exchange_id, attempts \\ 50) do
    executions =
      case SystemTestHelper.list_pipeline_executions(tenant_id,
             pipeline_id: pipeline_id,
             limit: 20
           ) do
        {:ok, list} -> list
        {:error, reason} -> flunk("failed to list pipeline executions: #{inspect(reason)}")
      end

    case Enum.find(executions, &(&1["exchange_id"] == exchange_id)) do
      nil when attempts > 0 ->
        Process.sleep(100)
        recorded_steps(tenant_id, pipeline_id, exchange_id, attempts - 1)

      nil ->
        flunk("no pipeline execution recorded for exchange #{exchange_id}")

      execution ->
        get_in(execution, ["summary", "steps"]) || []
    end
  end

  defp configuration_step(tenant_id, pipeline_id, exchange_id, attempts \\ 50) do
    executions =
      case SystemTestHelper.list_pipeline_executions(tenant_id,
             pipeline_id: pipeline_id,
             limit: 20
           ) do
        {:ok, list} -> list
        {:error, reason} -> flunk("failed to list pipeline executions: #{inspect(reason)}")
      end

    case Enum.find(executions, &(&1["exchange_id"] == exchange_id)) do
      nil when attempts > 0 ->
        Process.sleep(100)
        configuration_step(tenant_id, pipeline_id, exchange_id, attempts - 1)

      nil ->
        flunk(
          "no pipeline execution recorded for exchange #{exchange_id}; got " <>
            inspect(Enum.map(executions, &Map.take(&1, ["exchange_id", "inserted_at"])))
        )

      execution ->
        steps = get_in(execution, ["summary", "steps"]) || []
        step = Enum.find(steps, &(&1["plugin"] == "configuration"))
        assert step != nil, "no configuration step in #{inspect(execution["summary"])}"
        # The step's own run time differs between any two runs, mode or not, and
        # its reductions differ between the modes: the two run different code.
        Map.drop(step, ["time_us", "reductions"])
    end
  end

  # ── pipelines ──────────────────────────────────────────────────────────

  # `sections`: `before:`, `after:` (and `on_error:`) node lists.
  defp pipeline(name, path_prefix, sections) do
    Map.merge(
      %{
        name: "#{@name_prefix} #{name}",
        enabled: true,
        host_pattern: "localhost",
        priority: 1,
        conditions: [path_condition(path_prefix)]
      },
      Map.new(sections)
    )
  end

  defp path_condition(prefix),
    do: %{"type" => "path", "operator" => "starts_with", "pattern" => prefix}

  defp rewrite(rewrites), do: %{"plugin" => "rewrite", "settings" => %{"rewrites" => rewrites}}

  defp create_pipelines!(tenant_id, api_key, attrs_list) do
    ids =
      Enum.map(attrs_list, fn attrs ->
        case create_pipeline(tenant_id, attrs, api_key) do
          {:ok, %{id: id}} -> id
          {:error, body} -> flunk("failed to create pipeline #{attrs.name}: #{inspect(body)}")
        end
      end)

    propagate(tenant_id)
    ids
  end

  defp propagate(tenant_id) do
    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(400)
  end

  defp use_interpreted(tenant_id) do
    SystemTestHelper.deactivate_compiled_mode(tenant_id)
    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp create_pipeline(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    body =
      Jason.encode!(%{
        data: %{
          type: "pipeline",
          attributes:
            attrs
            |> Map.put_new(:implementation, [@upstream_step])
            |> Map.put(:tenant_id, tenant_id)
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key), retry: false) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create pipeline: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
        {:error, error}
    end
  end

  defp cleanup_parity_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    case Req.get(url, headers: auth_headers(api_key), retry: false) do
      {:ok, %{status: 200, body: body}} ->
        (body["data"] || [])
        |> Enum.filter(
          &String.starts_with?(get_in(&1, ["attributes", "name"]) || "", @name_prefix)
        )
        |> Enum.each(fn p ->
          case Req.delete("#{url}/#{p["id"]}", headers: auth_headers(api_key), retry: false) do
            {:ok, %{status: s}} when s in [200, 204, 404] -> :ok
            other -> Logger.error("Failed to delete pipeline #{p["id"]}: #{inspect(other)}")
          end
        end)

      other ->
        Logger.error("Failed to list pipelines for cleanup: #{inspect(other)}")
    end

    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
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
