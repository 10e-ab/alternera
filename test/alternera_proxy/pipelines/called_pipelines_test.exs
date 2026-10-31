defmodule AlterneraProxy.Pipelines.CalledPipelinesTest do
  @moduledoc """
  The pipelines a recorded Call step called, as they are now
  (`CalledPipelines`), and the Call step's row linking to the editor of the
  one it called while that still exists (`step_outcomes/1`).
  """
  use AlterneraProxy.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.CalledPipelines
  alias AlterneraProxy.Pipelines.DeletedNames
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  setup do
    {:ok, tenant: create_tenant(%{})}
  end

  defp call_step(pipeline_id, recorded_name, nested \\ []) do
    %{
      "id" => "get-item",
      "plugin" => "call",
      "outcome" => "called",
      "summary" => %{"pipeline_id" => pipeline_id, "pipeline_name" => recorded_name},
      "calls" => nested
    }
  end

  defp execution(tenant, steps),
    do: %{
      id: Ecto.UUID.generate(),
      tenant_id: tenant.id,
      exchange_id: Ecto.UUID.generate(),
      pipeline: nil,
      pipeline_id: nil,
      summary: %{"steps" => steps}
    }

  test "the called pipelines that exist, at any depth, with their names now", %{tenant: tenant} do
    called = insert_pipeline(%{tenant_id: tenant.id, name: "erp · get item"})
    nested = insert_pipeline(%{tenant_id: tenant.id, name: "inner"})
    gone = Ecto.UUID.generate()
    other_tenant = insert_pipeline(%{tenant_id: create_tenant(%{}).id, name: "elsewhere"})

    steps = [
      call_step(called.id, "old name", [call_step(nested.id, "inner")]),
      call_step(gone, "deleted one"),
      call_step(other_tenant.id, "elsewhere")
    ]

    [with_calls, without] =
      CalledPipelines.put_on_executions(
        [execution(tenant, steps), execution(tenant, [%{"plugin" => "rewrite"}])],
        tenant.id
      )

    assert CalledPipelines.called(with_calls) == %{
             called.id => "erp · get item",
             nested.id => "inner"
           }

    assert CalledPipelines.called(without) == %{}
    refute Map.has_key?(without, :called_pipelines)

    # The views' loaders reach it through `DeletedNames.put_on_executions/2`.
    [again] = DeletedNames.put_on_executions([execution(tenant, steps)], tenant.id)
    assert Map.has_key?(CalledPipelines.called(again), called.id)
  end

  describe "a Call step's row" do
    defp render_call(execution) do
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "s",
        steps: execution.summary["steps"],
        call_links: PipelineExecutionComponents.call_links(execution, "/monitor")
      )
      |> LazyHTML.from_fragment()
    end

    test "names the called pipeline and links to its flow", %{tenant: tenant} do
      called = insert_pipeline(%{tenant_id: tenant.id, name: "erp · get item"})

      [execution] =
        CalledPipelines.put_on_executions(
          [execution(tenant, [call_step(called.id, "old name")])],
          tenant.id
        )

      doc = render_call(execution)

      assert doc |> LazyHTML.query("#s-1-called") |> LazyHTML.text() =~ "erp · get item"
      link = LazyHTML.query(doc, "#s-1-called-pipeline")
      assert [href] = LazyHTML.attribute(link, "href")
      uri = URI.parse(href)
      assert uri.path == "/pipelines/#{called.id}/flow"

      assert URI.decode_query(uri.query) == %{
               "exchange" => execution.exchange_id,
               "pipeline_tab" => "executions",
               "tenant_id" => tenant.id
             }

      assert LazyHTML.attribute(link, "data-workbench-open") ==
               [
                 "pipeline-flow:#{called.id}?exchange=#{execution.exchange_id}&pipeline_tab=executions"
               ]

      assert link |> LazyHTML.text() =~ "Pipeline"
      # A literal icon span, not <.icon> (stream carve-out).
      assert doc
             |> LazyHTML.query("#s-1-called-pipeline span.hero-rectangle-group")
             |> Enum.count() == 1

      # The header names it, so the summary no longer lists its id and name.
      assert doc |> LazyHTML.query("#s-1-summary") |> Enum.count() == 0
    end

    test "a deleted called pipeline is named as recorded, with no link", %{tenant: tenant} do
      [execution] =
        CalledPipelines.put_on_executions(
          [execution(tenant, [call_step(Ecto.UUID.generate(), "deleted one")])],
          tenant.id
        )

      doc = render_call(execution)

      assert doc |> LazyHTML.query("#s-1-called") |> LazyHTML.text() =~ "deleted one"
      assert doc |> LazyHTML.query("#s-1-called-pipeline") |> Enum.count() == 0
    end

    test "no links without call_links (the editor's preview)", %{tenant: tenant} do
      called = insert_pipeline(%{tenant_id: tenant.id, name: "p"})

      doc =
        render_component(&PipelineExecutionComponents.step_outcomes/1,
          id: "s",
          steps: [call_step(called.id, "p")]
        )
        |> LazyHTML.from_fragment()

      assert doc |> LazyHTML.query("#s-1-called") |> LazyHTML.text() =~ "p"
      assert doc |> LazyHTML.query("#s-1-called-pipeline") |> Enum.count() == 0
    end
  end
end
