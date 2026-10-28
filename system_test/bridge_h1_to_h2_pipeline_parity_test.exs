# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.BridgeH1ToH2PipelineParityTest do
  @moduledoc """
  Post-T095 audit follow-up: close the two H1→H1 parity gaps on the
  H1→H2 bridge response path that the spy-injection work uncovered.

    1. **`pipelines_applied` / `applied_pipeline_ids` recording.** The H1→H1
       `do_emit_recording/4` thread `parsed.metadata` into the
       recording context so `http_exchanges` rows show which pipelines
       fired. `emit_bridge_recording/4` used to omit this; now it
       mirrors the H1→H1 ctx shape.

    2. **Response-header pipeline transformations.** The H1→H1 `recv_phase`
       calls `maybe_apply_response_transformations/4` (FR-020) before
       sending the head to inbound, so a pipeline that adds / mutates /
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

  alias AlterneraProxy.Proxy.{Authenticator, HttpExchange}
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming
  @moduletag :bridge_h1_to_h2_pipeline_parity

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
    test "matching pipeline with response transformation records pipelines_applied=true + pipeline id",
         %{tenant: tenant} do
      pipeline =
        create_pipeline(tenant.id, %{
          name: "bridge-pipeline-parity-add-header",
          enabled: true,
          host_pattern: "*",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/bridge-pipeline-add-header"}
          ],
          response_transformations: [
            %{"type" => "headers", "add" => %{"x-bridge-pipeline-marker" => "added-by-pipeline"}}
          ]
        })

      on_exit(fn -> cleanup_pipeline(pipeline) end)

      TestServer.add("/bridge-pipeline-add-header",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "upstream-body") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-pipeline-add-header"))

      assert response.status == 200

      # FR-020 bridge parity #1: the response header added by the pipeline
      # MUST appear on the response to the inbound client.
      assert find_header(response.headers, "x-bridge-pipeline-marker") == "added-by-pipeline",
             "bridge must apply response-header pipeline transformations; got headers: " <>
               inspect(response.headers)

      # Bridge parity #2: pipelines_applied + applied_pipeline_ids on the exchange.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "bridged exchange must be recorded"

      assert exchange.pipelines_applied == true,
             "bridged exchange with a matching pipeline must record pipelines_applied=true"

      assert is_list(exchange.applied_pipeline_ids) and pipeline.id in exchange.applied_pipeline_ids,
             "applied_pipeline_ids #{inspect(exchange.applied_pipeline_ids)} must contain the pipeline's id #{pipeline.id}"

      # Sanity: bridge actually engaged (upstream side recorded as HTTP/2).
      assert exchange.upstream_protocol == "HTTP/2"
    end

    test "no matching pipeline records pipelines_applied=false", %{tenant: tenant} do
      TestServer.add("/bridge-pipeline-none",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "no-pipeline-body") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-pipeline-none"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.pipelines_applied == false, "exchange without a matching pipeline must be false"
      assert exchange.applied_pipeline_ids in [nil, []], "no pipelines applied → empty list or nil"
    end
  end

  describe "response-header pipeline transformations on the bridge" do
    test "header-add pipeline injects the new response header", %{tenant: tenant} do
      pipeline =
        create_pipeline(tenant.id, %{
          name: "bridge-pipeline-parity-header-add",
          enabled: true,
          host_pattern: "*",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/bridge-pipeline-injection"}
          ],
          response_transformations: [
            %{"type" => "headers", "add" => %{"x-fr020-injected" => "yes"}}
          ]
        })

      on_exit(fn -> cleanup_pipeline(pipeline) end)

      TestServer.add("/bridge-pipeline-injection",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "body") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-pipeline-injection"))

      assert response.status == 200

      assert find_header(response.headers, "x-fr020-injected") == "yes",
             "pipeline's response-header add must reach the inbound client over the bridge"
    end

    test "pipeline transformation flows through with body-spy buffering enabled too",
         %{tenant: tenant} do
      # Cross-cut: the buffering leg of the spy code path also has to
      # honor the transformed header list — otherwise we'd ship the H2-
      # decoded headers in the buffered head and lose the transformation.
      pipeline =
        create_pipeline(tenant.id, %{
          name: "bridge-pipeline-parity-with-spy-body",
          enabled: true,
          host_pattern: "*",
          conditions: [
            %{"type" => "path", "operator" => "equals", "value" => "/bridge-pipeline-with-spy-body"}
          ],
          response_transformations: [
            %{"type" => "headers", "add" => %{"x-pipeline-plus-spy" => "both-active"}}
          ]
        })

      on_exit(fn -> cleanup_pipeline(pipeline) end)

      spy =
        create_spy(tenant.id, %{
          name: "bridge-pipeline-with-spy-body",
          conditions: %{
            "1" => %{
              "type" => "path",
              "operator" => "equals",
              "value" => "/bridge-pipeline-with-spy-body"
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

      TestServer.add("/bridge-pipeline-with-spy-body",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "shared-body") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-pipeline-with-spy-body"))

      assert response.status == 200
      assert response.body == "shared-body"

      # Pipeline-added header MUST be present even when spy buffering ran.
      assert find_header(response.headers, "x-pipeline-plus-spy") == "both-active",
             "pipeline's response header must survive the spy-buffering path"

      # Spy still reports success against the real body.
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-result") == "success"
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  defp create_pipeline(tenant_id, attrs) do
    {:ok, pipeline} =
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id))
      |> Ash.create(authorize?: false, tenant: tenant_id)

    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(150)
    pipeline
  end

  defp cleanup_pipeline(pipeline) do
    Ash.destroy!(pipeline, authorize?: false, tenant: pipeline.tenant_id)
    SystemTestHelper.invalidate_pipelines_cache(pipeline.tenant_id)
    Settings.refresh()
    Process.sleep(50)
  end

  defp create_spy(tenant_id, attrs) do
    {:ok, spy} =
      AlterneraProxy.Testing.Test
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
    pipelines =
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.read!(authorize?: false, tenant: tenant_id)
      |> Enum.filter(fn r -> String.starts_with?(r.name || "", "bridge-pipeline-parity-") end)

    Enum.each(pipelines, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))

    tests =
      AlterneraProxy.Testing.Test
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.read!(authorize?: false, tenant: tenant_id)
      |> Enum.filter(fn t -> String.starts_with?(t.name || "", "bridge-pipeline-") end)

    Enum.each(tests, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))

    if pipelines != [], do: SystemTestHelper.invalidate_pipelines_cache(tenant_id)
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
