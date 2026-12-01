defmodule AlterneraProxy.Pipelines.EngineFastPathTelemetryTest do
  @moduledoc """
  `Pipelines.Engine.apply_pipelines/3` answers a request to a host no
  pipeline names without evaluating anything (`:no_host_pipelines`). That
  path emitted no `[:alternera_proxy, :pipelines, :apply, *]` telemetry, and
  the stage-overhead series built from `:stop` (`overhead_routing`, the
  Metrics tab's "Pipelines" card) therefore described only the requests that
  had candidate pipelines.
  """

  # async: false — attaches a global :telemetry handler and clears node-wide
  # :pipelines_cache entries.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.Pipelines

  setup do
    tenant = create_tenant(%{name: "Fast Path #{System.unique_integer([:positive])}"})

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "erp only",
      host_pattern: "erp.local",
      enabled: true,
      priority: 100,
      conditions: []
    })

    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:alternera_proxy, :pipelines, :apply, :start],
          [:alternera_proxy, :pipelines, :apply, :stop]
        ],
        fn event, measurements, metadata, _config ->
          if metadata[:tenant_id] == tenant.id,
            do: send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
      Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    end)

    {:ok, tenant: tenant}
  end

  defp request(host) do
    %{
      method: "GET",
      path: "/",
      host: host,
      headers: %{"host" => host},
      query_string: "",
      scheme: "http",
      port: 80
    }
  end

  test "a host with no pipelines emits one :start and one :stop", %{tenant: tenant} do
    assert {:ok, request, []} =
             Pipelines.Engine.apply_pipelines(request("other.local"), tenant.id)

    assert request.pipeline_evaluation_mode == :no_host_pipelines

    assert_receive {:telemetry, [:alternera_proxy, :pipelines, :apply, :start], %{system_time: _},
                    %{evaluation_mode: :no_host_pipelines, request_host: "other.local"}}

    assert_receive {:telemetry, [:alternera_proxy, :pipelines, :apply, :stop], measurements,
                    %{evaluation_mode: :no_host_pipelines, pipeline_ids: []}}

    assert measurements.pipelines_matched == 0
    assert measurements.transformed == false
    assert is_integer(measurements.duration) and measurements.duration >= 0
    # The engine stamps the same number on the request it records.
    assert measurements.duration == request.pipeline_evaluation_time_us

    refute_receive {:telemetry, [:alternera_proxy, :pipelines, :apply, _], _, _}, 50
  end

  test "a host with pipelines still emits the pair once, without the fast-path mode", %{
    tenant: tenant
  } do
    assert {:ok, _request, _applied} =
             Pipelines.Engine.apply_pipelines(request("erp.local"), tenant.id)

    assert_receive {:telemetry, [:alternera_proxy, :pipelines, :apply, :start], _, start_meta}
    assert_receive {:telemetry, [:alternera_proxy, :pipelines, :apply, :stop], _, stop_meta}
    refute Map.has_key?(start_meta, :evaluation_mode)
    refute Map.has_key?(stop_meta, :evaluation_mode)

    refute_receive {:telemetry, [:alternera_proxy, :pipelines, :apply, _], _, _}, 50
  end

  # `Engine.no_steps_option/0`: the decision a codec makes in its own
  # process, without a task (`BodyMatch.decide_without_steps/4`).
  describe "under the no-steps option" do
    test "a host with no pipelines is decided, as without the option", %{tenant: tenant} do
      assert {:ok, {:head, {:unchanged, request, []}}} =
               Pipelines.BodyMatch.decide_without_steps(request("other.local"), tenant.id, false)

      assert request.pipeline_evaluation_mode == :no_host_pipelines
    end

    test "a host with pipelines is refused before any pipeline is matched", %{tenant: tenant} do
      assert Pipelines.BodyMatch.decide_without_steps(request("erp.local"), tenant.id, false) ==
               :steps

      # Nothing was evaluated: the apply pair is emitted past the host check.
      refute_receive {:telemetry, [:alternera_proxy, :pipelines, :apply, _], _, _}, 50
    end

    test "pipelines the caller names are refused whatever the host", %{tenant: tenant} do
      assert Pipelines.BodyMatch.decide_without_steps(request("other.local"), tenant.id, false,
               candidate_pipelines: []
             ) == :steps
    end
  end
end
