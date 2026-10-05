# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ConfigurationPluginTest do
  @moduledoc """
  The Configuration plugin through the live proxy: a pipeline's
  Configuration step with `timeout_ms`, `retry_policy` or
  `protocol_preference` replaces the tenant setting for the requests the
  pipeline matches, and the pipeline-execution row records, in the
  step's summary, which override reached the request.

  Each override gets one control request that matches no rule, so the
  tenant setting is shown to be in force, and one request that matches the
  rule, so the difference is the rule's doing:

    * `timeout_ms: 1000` against an upstream that answers after 3 s: the
      control (tenant timeout 10 s) gets its 200; the matched request gets
      a 504 in about a second.
    * `retry_policy: disabled` against an upstream that closes the first
      connection after reading the request head and answers on the second:
      the control is re-sent under the tenant's `safe` policy and gets the
      200; the matched request is not and gets a 502.
    * `protocol_preference: http2` for a tenant that prefers HTTP/1.1 but
      allows h2c, against an upstream that speaks both: the control is
      recorded with upstream protocol HTTP/1.1; the matched request rides
      the H1-to-H2 bridge and is recorded with HTTP/2.

  The unlicensed behaviour is covered by the unit tests; here the running
  proxy must license `configuration_plugin`. When it does not, creating the
  Configuration step is refused, or the execution row records the step
  with outcome `unlicensed`; either way the test says so rather than
  failing on the status code alone.

  The tenant settings this file changes (`read_timeout_ms`, `retry_policy`,
  the outbound protocol trio) are captured in `setup_all` and restored on
  exit; rules are named `rule-override-*` and swept on entry and exit.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming
  @moduletag :configuration_plugin

  @rule_prefix "rule-override-"
  @tenant_timeout_ms 10_000
  @restored_settings [
    :read_timeout_ms,
    :retry_policy,
    :allowed_outbound_protocols,
    :outbound_protocol_preference,
    :http2_fallback_to_http1
  ]

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on PROXY_PORT")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    original = Map.take(tenant, @restored_settings)
    compiled? = compiled_mode?(tenant.id)

    sweep_rules(tenant.id, compiled?)

    # A known tenant baseline: a 10 s read timeout the control requests stay
    # well inside, the `safe` retry policy the control relies on, and an
    # HTTP/1.1 preference with h2c allowed so only a rule can engage the
    # H1-to-H2 bridge.
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        read_timeout_ms: @tenant_timeout_ms,
        retry_policy: :safe,
        allowed_outbound_protocols: [:http1, :https1, :h2c, :h2],
        outbound_protocol_preference: :http1,
        http2_fallback_to_http1: true
      })

    on_exit(fn ->
      sweep_rules(tenant.id, compiled?)

      case SystemTestHelper.update_tenant_via_api(tenant.id, original) do
        {:ok, _} -> :ok
        {:error, error} -> Logger.error("Failed to restore tenant settings: #{inspect(error)}")
      end
    end)

    {:ok, tenant: tenant, compiled?: compiled?}
  end

  setup do
    {:ok, _pid} = TestServer.start(scheme: :http)
    Process.sleep(100)
    :ok
  end

  describe "timeout_ms" do
    test "a matched rule's timeout bounds the upstream response instead of the tenant's",
         %{tenant: tenant, compiled?: compiled?} do
      rule =
        create_pipeline(tenant.id, compiled?, %{
          name: @rule_prefix <> "timeout",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/override-timeout"}
          ],
          steps: [configuration_step(%{"timeout_ms" => 1_000})]
        })

      on_exit(fn -> cleanup_rule(rule, compiled?) end)

      # The handlers sleep inside TestServer's instance process, so kill it
      # on exit rather than let TestServer's own route verification queue
      # behind the sleeping override request (see error_handling_test.exs).
      ts_instance = TestServer.get_instance()
      on_exit(fn -> Process.alive?(ts_instance) && Process.exit(ts_instance, :kill) end)

      TestServer.add("/override-timeout-control",
        via: :get,
        to: fn conn ->
          Process.sleep(1_500)
          Plug.Conn.send_resp(conn, 200, "slow-but-in-time")
        end
      )

      TestServer.add("/override-timeout",
        via: :get,
        to: fn conn ->
          Process.sleep(3_000)
          Plug.Conn.send_resp(conn, 200, "too-late")
        end
      )

      # Control: no rule, the tenant's 10 s timeout lets a 1.5 s answer through.
      {control, _} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/override-timeout-control"))

      assert control.status == 200,
             "control request must succeed under the tenant timeout, got #{control.status}"

      started = System.monotonic_time(:millisecond)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/override-timeout"))

      elapsed = System.monotonic_time(:millisecond) - started

      assert response.status == 504,
             "rule timeout_ms=1000 must produce a 504, got #{response.status}"

      assert elapsed < 2_500,
             "the 504 must come from the rule's 1 s timeout, took #{elapsed} ms"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5_000)
      assert exchange != nil, "the timed-out exchange must be recorded"
      assert exchange.status_code == 504
      assert rule.id in (exchange.applied_pipeline_ids || [])

      assert_override_applied(tenant.id, rule, %{"timeout_ms" => 1_000})
    end
  end

  describe "retry_policy" do
    test "a matched rule's `disabled` stops the re-send the tenant's `safe` policy allows",
         %{tenant: tenant, compiled?: compiled?} do
      rule =
        create_pipeline(tenant.id, compiled?, %{
          name: @rule_prefix <> "retry",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/override-retry"}
          ],
          steps: [configuration_step(%{"retry_policy" => "disabled"})]
        })

      on_exit(fn -> cleanup_rule(rule, compiled?) end)

      # Control: the upstream closes the first connection on it; under the
      # tenant's `safe` policy the GET is re-sent on a fresh one and succeeds.
      control_port = flaky_upstream()

      {control, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{control_port}/override-retry-control"
        )

      assert control.status == 200,
             "control request must be re-sent under the tenant's safe policy, got #{control.status}"

      # Matched: same upstream behaviour, but the rule forbids the re-send.
      port = flaky_upstream()

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "http://127.0.0.1:#{port}/override-retry")

      assert response.status == 502,
             "rule retry_policy=disabled must surface the closed connection as 502, got #{response.status}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5_000)
      assert exchange != nil, "the failed exchange must be recorded"
      assert exchange.status_code == 502
      assert rule.id in (exchange.applied_pipeline_ids || [])

      assert_override_applied(tenant.id, rule, %{"retry_policy" => "disabled"})
    end
  end

  describe "protocol_preference" do
    test "a matched rule's `http2` engages the H1-to-H2 bridge for a tenant that prefers HTTP/1.1",
         %{tenant: tenant, compiled?: compiled?} do
      rule =
        create_pipeline(tenant.id, compiled?, %{
          name: @rule_prefix <> "protocol",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/override-protocol"}
          ],
          steps: [configuration_step(%{"protocol_preference" => "http2"})]
        })

      on_exit(fn -> cleanup_rule(rule, compiled?) end)

      # TestServer's Bandit speaks HTTP/1.1 and h2c on the same port, so the
      # recorded upstream protocol is what tells the two legs apart.
      TestServer.add("/override-protocol-control",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "over-h1") end
      )

      TestServer.add("/override-protocol",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "over-h2") end
      )

      {control, control_test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/override-protocol-control"))

      assert control.status == 200

      control_exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, control_test_id, timeout: 5_000)

      assert control_exchange != nil, "the control exchange must be recorded"

      assert control_exchange.upstream_protocol == "HTTP/1.1",
             "control must follow the tenant's HTTP/1.1 preference, got " <>
               inspect(control_exchange.upstream_protocol)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/override-protocol"))

      assert response.status == 200, "bridged request must succeed, got #{response.status}"
      assert response.body == "over-h2"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5_000)
      assert exchange != nil, "the bridged exchange must be recorded"

      assert exchange.upstream_protocol == "HTTP/2",
             "rule protocol_preference=http2 must engage the bridge, got " <>
               inspect(exchange.upstream_protocol)

      assert rule.id in (exchange.applied_pipeline_ids || [])

      assert_override_applied(tenant.id, rule, %{"protocol_preference" => "http2"})
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  # An HTTP/1.1 upstream on a fresh port that closes the first accepted
  # connection after reading the request head and answers every later one.
  # A fresh port per request keeps the proxy's pool out of the picture.
  defp flaky_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    pid = spawn(fn -> accept_loop(listener, 1) end)
    on_exit(fn -> Process.alive?(pid) && Process.exit(pid, :kill) end)

    port
  end

  defp accept_loop(listener, index) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        spawn(fn -> flaky_handler(sock, index) end)
        accept_loop(listener, index + 1)

      _ ->
        :gen_tcp.close(listener)
    end
  end

  defp flaky_handler(sock, index) do
    case read_head(sock) do
      {:ok, _head} when index == 1 ->
        :gen_tcp.close(sock)

      {:ok, _head} ->
        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        )

        :gen_tcp.close(sock)

      {:error, reason} ->
        Logger.warning("flaky upstream connection #{index} closed early: #{inspect(reason)}")
        :gen_tcp.close(sock)
    end
  end

  defp read_head(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        acc = acc <> bytes
        if String.contains?(acc, "\r\n\r\n"), do: {:ok, acc}, else: read_head(sock, acc)

      err ->
        err
    end
  end

  defp configuration_step(settings), do: %{"plugin" => "configuration", "settings" => settings}

  # The pipeline-execution row names the override that reached the request in
  # its Configuration step's summary. An `unlicensed` outcome in its place
  # means the proxy under test does not license `configuration_plugin`, which is a
  # precondition failure, not a proxy bug; say so.
  defp assert_override_applied(tenant_id, rule, expected) do
    execution = wait_for_rule_execution(tenant_id, rule.id)
    summary = execution["summary"] || %{}
    step = Enum.find(summary["steps"] || [], &(&1["plugin"] == "configuration"))

    assert step != nil,
           "expected a configuration step in the execution summary, got " <> inspect(summary)

    refute step["outcome"] == "unlicensed",
           "the proxy under test does not license configuration_plugin " <>
             "(execution recorded the configuration step as unlicensed); " <>
             "this file needs a licensed proxy"

    assert step["outcome"] == "applied",
           "expected the configuration step to be applied, got " <> inspect(step)

    overrides = get_in(step, ["summary", "overrides"])

    assert overrides == expected,
           "expected the execution row to record #{inspect(expected)}, got " <>
             inspect(overrides) <> " in " <> inspect(summary)
  end

  defp wait_for_rule_execution(tenant_id, pipeline_id, attempts \\ 50) do
    case SystemTestHelper.list_pipeline_executions(tenant_id, pipeline_id: pipeline_id, limit: 5) do
      {:ok, [execution | _]} ->
        execution

      {:ok, []} when attempts > 0 ->
        Process.sleep(100)
        wait_for_rule_execution(tenant_id, pipeline_id, attempts - 1)

      {:ok, []} ->
        flunk("no rule execution recorded for rule #{pipeline_id}")

      {:error, reason} ->
        flunk("failed to list rule executions: #{inspect(reason)}")
    end
  end

  # Interpreted evaluation reads the rules table through the cache; compiled
  # evaluation reads the active module, which only knows the rules it was
  # built from, so a tenant in compiled mode is recompiled after every
  # change to keep its mode and see the rule.
  defp compiled_mode?(tenant_id) do
    case Pipelines.get_compilation_status_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [%{active_version: version} | _]} when is_integer(version) -> true
      {:ok, _} -> false
      {:error, error} -> raise "failed to read compilation status: #{inspect(error)}"
    end
  end

  defp create_pipeline(tenant_id, compiled?, attrs) do
    attrs =
      Map.merge(
        %{enabled: true, host_pattern: "*", priority: 10, tenant_id: tenant_id},
        attrs
      )

    rule =
      Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.create(authorize?: false, tenant: tenant_id)
      |> case do
        {:ok, rule} ->
          rule

        {:error, error} ->
          message = Exception.message(error)

          if message =~ "licence feature" do
            flunk(
              "the proxy under test does not license configuration_plugin " <>
                "(creating the configuration step was refused: #{message}); " <>
                "this file needs a licensed proxy"
            )
          else
            flunk("failed to create pipeline #{inspect(attrs[:name])}: #{message}")
          end
      end

    propagate_rules(tenant_id, compiled?)
    rule
  end

  defp cleanup_rule(rule, compiled?) do
    Ash.destroy!(rule, authorize?: false, tenant: rule.tenant_id)
    propagate_rules(rule.tenant_id, compiled?)
  end

  defp propagate_rules(tenant_id, compiled?) do
    if compiled? do
      case SystemTestHelper.compile_and_activate_pipelines(tenant_id) do
        {:ok, _} -> :ok
        {:error, reason} -> raise "failed to recompile rules: #{inspect(reason)}"
      end
    end

    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(150)
  end

  defp sweep_rules(tenant_id, compiled?) do
    rules =
      Pipelines.Pipeline
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.read!(authorize?: false, tenant: tenant_id)
      |> Enum.filter(&String.starts_with?(&1.name || "", @rule_prefix))

    Enum.each(rules, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))
    if rules != [], do: propagate_rules(tenant_id, compiled?)
  rescue
    e ->
      Logger.warning("rule sweep failed: #{inspect(e)}")
      :ok
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
