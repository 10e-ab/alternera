defmodule AlterneraProxy.Pipelines.DeletedNamesTest do
  @moduledoc """
  A deleted pipeline's last name, read from its versions: one pipeline, a
  batch, and put on the executions the modal and the Executions tab show.
  """
  use AlterneraProxy.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1, insert_pipeline_execution: 1]

  alias AlterneraProxy.Pipelines.DeletedNames
  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  setup do
    {:ok, tenant: create_tenant(%{})}
  end

  defp rename!(pipeline, name) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{name: name}, authorize?: false)
    |> Ash.update!(tenant: pipeline.tenant_id)
  end

  defp destroy!(pipeline),
    do: Ash.destroy!(pipeline, authorize?: false, tenant: pipeline.tenant_id)

  describe "last_name/2 and last_names/2" do
    test "the name a deleted pipeline last had, renames included", %{tenant: tenant} do
      pipeline =
        tenant.id |> then(&insert_pipeline(%{tenant_id: &1, name: "First"})) |> rename!("Second")

      destroy!(pipeline)

      assert DeletedNames.last_name(pipeline.id, tenant.id) == "Second"
    end

    test "one read for several, without ids no version names", %{tenant: tenant} do
      a = insert_pipeline(%{tenant_id: tenant.id, name: "Alpha"})
      b = insert_pipeline(%{tenant_id: tenant.id, name: "Beta"}) |> rename!("Beta renamed")
      destroy!(a)
      destroy!(b)
      unknown = Ecto.UUID.generate()

      assert DeletedNames.last_names([a.id, b.id, unknown, a.id], tenant.id) ==
               %{a.id => "Alpha", b.id => "Beta renamed"}

      assert DeletedNames.last_names([], tenant.id) == %{}
    end

    test "another tenant's pipeline is not named", %{tenant: tenant} do
      other = create_tenant(%{})
      pipeline = insert_pipeline(%{tenant_id: other.id, name: "Elsewhere"})
      destroy!(pipeline)

      assert DeletedNames.last_names([pipeline.id], tenant.id) == %{}
    end
  end

  describe "put_on_executions/2" do
    test "names an execution whose pipeline is gone, and only that one", %{tenant: tenant} do
      live = insert_pipeline(%{tenant_id: tenant.id, name: "Still here"})
      gone = insert_pipeline(%{tenant_id: tenant.id, name: "Gone now"})

      for pipeline <- [live, gone] do
        insert_pipeline_execution(%{tenant_id: tenant.id, pipeline_id: pipeline.id})
      end

      destroy!(gone)

      executions =
        PipelineExecution
        |> Ash.Query.put_context(:unbounded_traffic_scan, "a test tenant's two rows")
        |> Ash.Query.load(:pipeline)
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> DeletedNames.put_on_executions(tenant.id)

      by_pipeline = Map.new(executions, &{&1.pipeline_id, &1})

      assert DeletedNames.deleted_name(by_pipeline[gone.id]) == "Gone now"
      assert DeletedNames.deleted_name(by_pipeline[live.id]) == nil
      assert by_pipeline[live.id].pipeline.name == "Still here"
    end

    test "names a live broadcast's plain map too", %{tenant: tenant} do
      gone = insert_pipeline(%{tenant_id: tenant.id, name: "Broadcast gone"})
      destroy!(gone)

      [execution] =
        DeletedNames.put_on_executions(
          [%{id: Ecto.UUID.generate(), pipeline_id: gone.id, pipeline: nil}],
          tenant.id
        )

      assert DeletedNames.deleted_name(execution) == "Broadcast gone"
    end
  end

  describe "in the executions modal" do
    test "the steps title names a deleted pipeline, marked deleted" do
      execution = %{
        id: Ecto.UUID.generate(),
        pipeline_id: Ecto.UUID.generate(),
        pipeline: nil,
        deleted_pipeline_name: "Gone now",
        summary: %{"steps" => []}
      }

      html = render_component(&PipelineExecutionComponents.steps_section/1, execution: execution)

      assert html =~ "Steps (0): Gone now (deleted)"
      refute html =~ "Pipeline #{String.slice(execution.pipeline_id, 0, 8)}"
    end

    test "an exchange's executions are listed in the order their pipelines ran" do
      second = %{id: "b", summary: %{"pipeline_order" => 1}}
      first = %{id: "a", summary: %{"pipeline_order" => 0}}

      assert ExchangeExecutions.in_chain_order([second, first]) == [first, second]
    end
  end
end
