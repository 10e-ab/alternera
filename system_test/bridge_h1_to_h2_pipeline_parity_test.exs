# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.BridgeH1ToH2PipelineParityTest do
  @moduledoc """
  Post-T095 audit follow-up: close the two H1→H1 parity gaps on the
  H1→H2 bridge response path that the spy-injection work uncovered.

    1. **`pipelines_applied` / `applied_pipeline_ids` recording.** The H1→H1
       `do_emit_recording/4` thread `parsed.pipeline_meta` into the
       recording context so `http_exchanges` rows show which rules
       fired. `emit_bridge_recording/4` used to omit this; now it
       mirrors the H1→H1 ctx shape.

    2. **Response-header rule transformations.** The H1→H1 `recv_phase`
       calls `maybe_apply_response_transformations/4` (FR-020) before
       sending the head to inbound, so a rule that adds / mutates /
       removes a response header is honored. The bridge translator
       previously emitted the H2-decoded headers verbatim with no
       transformation pass; now the translator applies the same
       transformer using `:applied_pipelines` threaded into `start/5`
       opts, and rides the transformed list back to the owner via
       the `:exchange_done` summary's `response_h1_headers` field so
       the recording also reflects what the client saw.

  Setup mirrors `bridge_h1_to_h2_spy_test.exs`: H1 inbound client +
  tenant `outbound_protocol_preference: :http2` + h2c-only Bandit
  upstream so the bridge actually engages.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias ReactiveProxy.Proxy.{Authenticator, HttpExchange}
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming
  @moduletag :bridge_h1_to_h2_rule_parity

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on PROXY_PORT")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      cleanup_artifacts(tenant.id)
    end)

    {:ok, tenant: tenant}
  end

  setup ctx do
    TestServer.start(
      scheme: :http,
      http_server: {
        TestServer.HTTPServer.Bandit,
        [
          http_1_options: [enabled: false],
          http_2_options: [enabled: true]
        ]
      }
    )

    Process.sleep(100)
    cleanup_artifacts(ctx.tenant.id)
    {:ok, ctx}
  end

  describe "pipelines_applied recording on the bridge" do
    test "matching rule with response transformation records pipelines_applied=true + rule id",
         %{tenant: tenant} do
      rule =
        create_pipeline(tenant.id, %{
          name: "bridge-rule-parity-add-header",
          enabled: true,
          host_pattern: "*",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/bridge-rule-add-header"}
          ],
          response_transformations: [
            %{"type" => "headers", "add" => %{"x-bridge-rule-marker" => "added-by-rule"}}
          ]
        })

      on_exit(fn -> cleanup_rule(rule) end)

      TestServer.add("/bridge-rule-add-header",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "upstream-body") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-rule-add-header"))

      assert response.status == 200

      # FR-020 bridge parity #1: the response header added by the rule
      # MUST appear on the response to the inbound client.
      assert find_header(response.headers, "x-bridge-rule-marker") == "added-by-rule",
             "bridge must apply response-header rule transformations; got headers: " <>
               inspect(response.headers)

      # Bridge parity #2: pipelines_applied + applied_pipeline_ids on the exchange.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "bridged exchange must be recorded"

      assert exchange.pipelines_applied == true,
             "bridged exchange with a matching rule must record pipelines_applied=true"

      assert is_list(exchange.applied_pipeline_ids) and rule.id in exchange.applied_pipeline_ids,
             "applied_pipeline_ids #{inspect(exchange.applied_pipeline_ids)} must contain the rule's id #{rule.id}"

      # Sanity: bridge actually engaged (upstream side recorded as HTTP/2).
      assert exchange.upstream_protocol == "HTTP/2"
    end

    test "no matching rule records pipelines_applied=false", %{tenant: tenant} do
      TestServer.add("/bridge-rule-none",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "no-rule-body") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-rule-none"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.pipelines_applied == false, "exchange without a matching rule must be false"
      assert exchange.applied_pipeline_ids in [nil, []], "no rules applied → empty list or nil"
    end
  end

  describe "response-header rule transformations on the bridge" do
    test "header-add rule injects the new response header", %{tenant: tenant} do
      rule =
        create_pipeline(tenant.id, %{
          name: "bridge-rule-parity-header-add",
          enabled: true,
          host_pattern: "*",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/bridge-rule-injection"}
          ],
          response_transformations: [
            %{"type" => "headers", "add" => %{"x-fr020-injected" => "yes"}}
          ]
        })

      on_exit(fn -> cleanup_rule(rule) end)

      TestServer.add("/bridge-rule-injection",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "body") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-rule-injection"))

      assert response.status == 200

      assert find_header(response.headers, "x-fr020-injected") == "yes",
             "rule's response-header add must reach the inbound client over the bridge"
    end

    test "rule transformation flows through with body-spy buffering enabled too",
         %{tenant: tenant} do
      # Cross-cut: the buffering leg of the spy code path also has to
      # honor the transformed header list — otherwise we'd ship the H2-
      # decoded headers in the buffered head and lose the transformation.
      rule =
        create_pipeline(tenant.id, %{
          name: "bridge-rule-parity-with-spy-body",
          enabled: true,
          host_pattern: "*",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/bridge-rule-with-spy-body"}
          ],
          response_transformations: [
            %{"type" => "headers", "add" => %{"x-rule-plus-spy" => "both-active"}}
          ]
        })

      on_exit(fn -> cleanup_rule(rule) end)

      spy =
        create_spy(tenant.id, %{
          name: "bridge-rule-with-spy-body",
          conditions: %{
            "1" => %{
              "type" => "path",
              "operator" => "equals",
              "value" => "/bridge-rule-with-spy-body"
            }
          },
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-body",
                "type" => "response_body",
                "operator" => "equals",
                "value" => "shared-body",
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-rule-with-spy-body",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "shared-body") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-rule-with-spy-body"))

      assert response.status == 200
      assert response.body == "shared-body"

      # Rule-added header MUST be present even when spy buffering ran.
      assert find_header(response.headers, "x-rule-plus-spy") == "both-active",
             "rule's response header must survive the spy-buffering path"

      # Spy still reports success against the real body.
      assert find_header(response.headers, "reactive-proxy-test-executed") == "true"
      assert find_header(response.headers, "reactive-proxy-test-result") == "success"
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  defp create_pipeline(tenant_id, attrs) do
    {:ok, rule} =
      ReactiveProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id))
      |> Ash.create(authorize?: false, tenant: tenant_id)

    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(150)
    rule
  end

  defp cleanup_rule(rule) do
    Ash.destroy!(rule, authorize?: false, tenant: rule.tenant_id)
    SystemTestHelper.invalidate_pipelines_cache(rule.tenant_id)
    Settings.refresh()
    Process.sleep(50)
  end

  defp create_spy(tenant_id, attrs) do
    {:ok, spy} =
      ReactiveProxy.Testing.Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(attrs, %{
          tenant_id: tenant_id,
          type: :spy,
          enabled: true,
          status_code: 200
        })
      )
      |> Ash.create(authorize?: false, tenant: tenant_id)

    SystemTestHelper.invalidate_tests_cache(tenant_id)
    Process.sleep(100)
    spy
  end

  defp cleanup_spy(spy) do
    Ash.destroy!(spy, authorize?: false, tenant: spy.tenant_id)
    Settings.refresh()
  end

  defp cleanup_artifacts(tenant_id) do
    rules =
      ReactiveProxy.Pipelines.Pipeline
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.read!(authorize?: false, tenant: tenant_id)
      |> Enum.filter(fn r -> String.starts_with?(r.name || "", "bridge-rule-parity-") end)

    Enum.each(rules, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))

    tests =
      ReactiveProxy.Testing.Test
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.read!(authorize?: false, tenant: tenant_id)
      |> Enum.filter(fn t -> String.starts_with?(t.name || "", "bridge-rule-") end)

    Enum.each(tests, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))

    if rules != [], do: SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    if tests != [], do: SystemTestHelper.invalidate_tests_cache(tenant_id)

    Process.sleep(100)
  rescue
    e ->
      Logger.warning("cleanup failed: #{inspect(e)}")
      :ok
  end

  defp find_header(headers, name) do
    name = String.downcase(name)
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v, else: nil end)
  end

  # Silence unused alias warning — HttpExchange is referenced via
  # `SystemTestHelper.wait_for_exchange_by_test_id` indirectly but not
  # directly here. Keep the alias for future direct queries.
  _ = HttpExchange
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
