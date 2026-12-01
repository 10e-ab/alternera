defmodule Alternera.Pipelines.EnvironmentSettingsTest do
  @moduledoc """
  An environment's `settings` are the Configuration step's keys, read on
  write (`Testing.Changes.NormalizeEnvironmentSettings`) and applied to
  the requests that run in it as the lowest layer of the directives
  (`Pipelines.EnvironmentSettings`): beneath a matched pipeline's
  Configuration step, also when no pipeline matched, and in the runner's
  exchange so a step that reads them sees them.

  async: false — the licence is overridden for the whole node.
  """
  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory

  alias Alternera.Licensing
  alias Alternera.Pipelines
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.ProxyHook
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment

  setup do
    licence(true)
    tenant = TestHelpers.create_tenant()

    qa =
      environment(tenant, "QA", %{
        "error_detail" => "full",
        "timeout_ms" => "60000",
        "retry_policy" => "safe_methods",
        "record_execution" => "off",
        "redact_headers" => ["x-qa"],
        "response_decompression" => "default"
      })

    :ets.delete(:pipelines_cache, {tenant.id, :pipelines})
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    on_exit(fn ->
      :ets.delete(:pipelines_cache, {tenant.id, :pipelines})
      Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
      EnvironmentSettings.clear()
    end)

    %{tenant: tenant, qa: qa}
  end

  defp licence(enabled?) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{
        environments: enabled?,
        configuration_plugin: true
      })
    )
  end

  defp environment(tenant, name, settings) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: name, settings: settings})
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp request(tenant, host, environment) do
    %{
      method: "GET",
      path: "/orders",
      host: host,
      headers: %{"host" => host},
      query_string: "",
      scheme: "https",
      port: 443,
      body: nil,
      request_id: Ecto.UUID.generate(),
      tenant_id: tenant.id,
      auth_info: environment && %{environment_id: environment.id}
    }
  end

  @fail %{
    "id" => "check",
    "plugin" => "fail",
    "settings" => %{"type" => "bad_request", "message" => "q is required", "status" => 400}
  }

  defp inner(%{fail_closed_answer: %{body: body}}),
    do: body |> Jason.decode!() |> get_in(["error", "innererror"])

  defp message(%{fail_closed_answer: %{body: body}}),
    do: body |> Jason.decode!() |> get_in(["error", "message"])

  describe "writing settings" do
    test "stores what the parser read, in today's vocabulary", %{qa: qa} do
      assert qa.settings == %{
               "error_detail" => "full",
               "timeout_ms" => 60_000,
               "retry_policy" => "safe",
               "record_execution" => false,
               "redact_headers" => ["x-qa"]
             }
    end

    test "refuses an unknown key and a value it cannot read", %{tenant: tenant, qa: qa} do
      assert {:error, error} =
               Environment
               |> Ash.Changeset.for_create(:create, %{
                 tenant_id: tenant.id,
                 name: "Prod",
                 settings: %{"colour" => "red"}
               })
               |> Ash.create(authorize?: false, tenant: tenant.id)

      assert Exception.message(error) =~ "unknown setting(s): colour"

      assert {:error, error} =
               qa
               |> Ash.Changeset.for_update(:update, %{settings: %{"timeout_ms" => 5}})
               |> Ash.update(authorize?: false, tenant: tenant.id)

      assert Exception.message(error) =~ "unreadable value(s): timeout_ms=5"
    end

    test "an update applies at once on this node", %{tenant: tenant, qa: qa} do
      assert %{error_detail: :full} = EnvironmentSettings.directives(qa.id)

      qa
      |> Ash.Changeset.for_update(:update, %{settings: %{"error_detail" => "none"}})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      assert EnvironmentSettings.directives(qa.id) == %{error_detail: :none}
    end
  end

  describe "applying settings" do
    test "a request in the environment gets its directives, one in none gets none",
         %{tenant: tenant, qa: qa} do
      assert EnvironmentSettings.for_request(request(tenant, "h", qa)) == %{
               error_detail: :full,
               timeout_ms: 60_000,
               retry_policy: :safe,
               record_execution: false,
               redact_headers: ["x-qa"]
             }

      assert EnvironmentSettings.for_request(request(tenant, "h", nil)) == %{}
    end

    test "nothing applies without the environments licence", %{tenant: tenant, qa: qa} do
      licence(false)
      assert EnvironmentSettings.for_request(request(tenant, "h", qa)) == %{}
    end

    test "they reach the doors when no pipeline matched", %{tenant: tenant, qa: qa} do
      {:ok, tracked, []} =
        Pipelines.Engine.apply_pipelines(request(tenant, "nothing.local", qa), tenant.id)

      assert tracked.directives.error_detail == :full
      assert tracked.directives.timeout_ms == 60_000

      {:ok, tracked, []} =
        Pipelines.Engine.apply_pipelines(request(tenant, "nothing.local", nil), tenant.id)

      assert Map.get(tracked, :directives, %{}) == %{}
    end

    test "a matched pipeline's Configuration step wins, redaction lists add up",
         %{tenant: tenant, qa: qa} do
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "orders",
        host_pattern: "api.local",
        enabled: true,
        on_receive: [
          %{
            "plugin" => "configuration",
            "id" => "cfg",
            "settings" => %{"error_detail" => "none", "redact_headers" => ["x-pipe"]}
          }
        ]
      })

      {:ok, tracked, [_applied]} =
        Pipelines.Engine.apply_pipelines(request(tenant, "api.local", qa), tenant.id)

      assert tracked.directives.error_detail == :none
      assert tracked.directives.timeout_ms == 60_000
      assert tracked.directives.redact_headers == ["x-qa", "x-pipe"]
    end

    test "the runner's exchange starts from them", %{tenant: tenant, qa: qa} do
      assert Runner.exchange(request(tenant, "h", qa)).directives.error_detail == :full

      assert Runner.exchange(
               Map.put(request(tenant, "h", qa), :pipeline_state, %{
                 directives: %{error_detail: :pipeline}
               })
             ).directives.error_detail == :pipeline

      assert Runner.exchange(request(tenant, "h", nil)).directives == %{}
    end

    test "a failing step answers at the environment's error detail",
         %{tenant: tenant, qa: qa} do
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "orders",
        host_pattern: "api.local",
        enabled: true,
        on_receive: [@fail]
      })

      {:ok, tracked, [_applied]} =
        Pipelines.Engine.apply_pipelines(request(tenant, "api.local", qa), tenant.id)

      assert %{status: :error, error: %Error{error_detail: :full}} = tracked.pipeline_result
      assert %{"step" => %{"id" => "check", "plugin" => "fail"}} = inner(tracked.pipeline_result)

      {:ok, tracked, [_applied]} =
        Pipelines.Engine.apply_pipelines(request(tenant, "api.local", nil), tenant.id)

      assert %{error: %Error{error_detail: nil}} = tracked.pipeline_result
      assert Map.keys(inner(tracked.pipeline_result)) == ["request_id"]
    end

    test "a decision that could not be made, or raised, still runs under them",
         %{tenant: tenant, qa: qa} do
      failed = ProxyHook.decision_failed(request(tenant, "h", qa), "timeout", "too slow")
      assert failed.directives.timeout_ms == 60_000
      assert message(failed.pipeline_result) == "too slow"

      refute ProxyHook.decision_failed(request(tenant, "h", nil), "timeout", "too slow")
             |> Map.fetch!(:pipeline_result)
             |> message() == "too slow"

      assert ProxyHook.decision_errored(request(tenant, "h", qa)).directives.error_detail ==
               :full

      assert ProxyHook.decision_errored(request(tenant, "h", nil)).directives == %{}
    end

    @tag :use_traffic_repo
    test "record_exchange: false keeps the environment's exchanges out of the table",
         %{tenant: tenant} do
      quiet = environment(tenant, "Load", %{"record_exchange" => false})

      {:ok, tracked, []} =
        Pipelines.Engine.apply_pipelines(request(tenant, "nothing.local", quiet), tenant.id)

      metadata = ExchangeMetadata.from_engine(%ExchangeMetadata{}, tracked, [])

      acc =
        [record_id: Uniq.UUID.uuid7(), request_headers: [{":method", "GET"}, {":path", "/"}]]
        |> Recording.start_stream()
        |> Recording.capture_response_headers([{":status", "200"}])
        |> Recording.capture_response_data("ok")

      assert :noop =
               Recording.emit(acc, %{
                 tenant_id: tenant.id,
                 client_ip: "127.0.0.1",
                 client_protocol: "HTTP/1.1",
                 metadata: metadata
               })
    end
  end
end
