defmodule ReactiveProxy.Pipelines.UnknownPluginStepTest do
  @moduledoc """
  A pipeline whose step names a plugin this installation does not have is
  kept: the step stays stored, is shown unavailable and never runs, and the
  pipeline's other steps run, interpreted and compiled alike. A write that
  keeps such a stored step as it was is accepted, so the pipeline stays
  editable; a write that adds or changes one is refused.
  """
  use ReactiveProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.Pipeline

  @unknown %{"plugin" => "future_plugin", "settings" => %{"level" => 3}}
  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]}
  }

  setup do
    {:ok, tenant_id: ReactiveProxy.TestHelpers.create_tenant().id}
  end

  # A pipeline stored while `future_plugin` was installed: the steps are
  # written past the resource, as the plugin's removal leaves them.
  defp stored_with_unknown_step(tenant_id) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant_id,
        name: "Has an unknown step",
        host_pattern: "api.example.com",
        on_request: [@header]
      })
      |> Ash.create!(authorize?: false, tenant: tenant_id)

    {1, _} =
      from(p in "pipelines", where: p.id == type(^pipeline.id, :binary_id))
      |> Repo.update_all(set: [on_request: [@unknown, @header]])

    Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant_id)
  end

  defp edit(pipeline, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(authorize?: false, tenant: pipeline.tenant_id)
  end

  describe "editing a pipeline that holds a step of an unknown plugin" do
    test "an edit that leaves the step as stored is accepted", %{tenant_id: tenant_id} do
      pipeline = stored_with_unknown_step(tenant_id)

      assert {:ok, %{description: "edited"}} = edit(pipeline, %{description: "edited"})

      reordered = [@header, @unknown]

      assert {:ok, %{on_request: steps}} =
               capture_log_result(fn -> edit(pipeline, %{on_request: reordered}) end)

      assert Enum.map(steps, &Map.delete(&1, "id")) == reordered
    end

    test "changing the unknown step's settings is refused", %{tenant_id: tenant_id} do
      pipeline = stored_with_unknown_step(tenant_id)
      changed = put_in(@unknown, ["settings", "level"], 4)

      assert {:error, _} = capture_log_result(fn -> edit(pipeline, %{on_request: [changed]}) end)
    end

    test "adding a step of another unknown plugin is refused", %{tenant_id: tenant_id} do
      pipeline = stored_with_unknown_step(tenant_id)
      other = %{"plugin" => "other_plugin", "settings" => %{}}

      assert {:error, _} =
               capture_log_result(fn ->
                 edit(pipeline, %{on_request: [@unknown, @header, other]})
               end)
    end
  end

  describe "running" do
    @request %{
      method: "GET",
      host: "api.example.com",
      path: "/",
      url: "http://api.example.com/",
      headers: %{},
      query_params: %{},
      query_string: "",
      scheme: "http",
      port: 80
    }

    test "the tenant's pipelines compile and the other steps run" do
      tenant = Ecto.UUID.generate()

      pipeline = %{
        "id" => Ecto.UUID.generate(),
        "name" => "Has an unknown step",
        "tenant_id" => tenant,
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        "host_pattern" => "api.example.com",
        "conditions" => [],
        "on_request" => [@unknown, @header]
      }

      capture_log(fn ->
        assert {:ok, result} =
                 Pipelines.Compiler.compile_pipelines(tenant, [pipeline], version: 1)

        assert {request, [matched]} = result.module_name.evaluate_cascade(@request)
        assert request.headers["X-A"] == "1"

        assert [
                 %{outcome: :unavailable, plugin: "future_plugin", path: "on_request/0"},
                 %{outcome: :applied, path: "on_request/1"}
               ] = matched.step_outcomes
      end)
    end

    test "interpreted evaluation runs the other steps" do
      tenant = Ecto.UUID.generate()

      pipeline = %{
        id: Ecto.UUID.generate(),
        name: "Has an unknown step",
        priority: 100,
        continue: false,
        host_pattern: "api.example.com",
        conditions: [],
        on_request: [@unknown, @header]
      }

      capture_log(fn ->
        assert {:ok, request, [applied]} =
                 Pipelines.Evaluator.evaluate(@request, tenant, [pipeline],
                   compiled_version_override: 0
                 )

        assert request.headers["X-A"] == "1"
        assert [%{outcome: :unavailable}, %{outcome: :applied}] = applied.step_outcomes
      end)
    end
  end

  # The plugins Rewrite and Transform replaced are not registered: a step
  # naming one is an unknown plugin like any other.
  describe "the retired request_transform and response_transform ids" do
    @retired [
      %{
        "plugin" => "request_transform",
        "settings" => %{"transformations" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]}
      },
      %{"plugin" => "response_transform", "settings" => %{"transformations" => []}}
    ]

    test "a new step naming one is refused as not installed", %{tenant_id: tenant_id} do
      for {step, id} <- Enum.zip(@retired, ["request_transform", "response_transform"]) do
        assert {:error, error} =
                 capture_log_result(fn ->
                   Pipeline
                   |> Ash.Changeset.for_create(:create, %{
                     tenant_id: tenant_id,
                     name: "Retired #{id}",
                     host_pattern: "api.example.com",
                     on_request: [step]
                   })
                   |> Ash.create(authorize?: false, tenant: tenant_id)
                 end)

        assert Exception.message(error) =~
                 ~s{on_request step on_request/0: plugin "#{id}" is not installed}
      end
    end

    test "a stored one is unavailable and never runs" do
      capture_log(fn ->
        assert %{
                 on_request: [
                   %{error: [request_error], module: nil, path: "on_request/0"},
                   %{error: [response_error], path: "on_request/1"}
                 ]
               } = Pipelines.Runner.prepare(%{on_request: @retired})

        assert request_error == ~s{plugin "request_transform" is not installed}
        assert response_error == ~s{plugin "response_transform" is not installed}
      end)
    end
  end

  defp capture_log_result(fun) do
    {result, _log} = with_log(fun)
    result
  end
end
