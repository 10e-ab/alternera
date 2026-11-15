defmodule AlterneraProxyWeb.PipelinesLive.EditorStepOutputsTest do
  @moduledoc """
  Step outputs in the pipeline editor (spec 056 S2): a Transform's From
  offers the earlier steps' outputs (`EditorTree.steps_before/2`), a
  stored one shows selected and saves back, and the steps' reads are
  listed as "Reads step outputs".
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Step Outputs #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "step_outputs_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, steps) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Step outputs #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50
      }
      |> Map.merge(AlterneraProxy.PipelineFactory.sections_from(steps))
      |> AlterneraProxy.PipelineFactory.to_flow(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp transform(id, extra \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => Map.merge(%{"direction" => "request", "actions" => []}, extra)
    }

  test "the second step's From offers the first step's output and keeps a stored one", %{
    conn: conn,
    tenant: tenant
  } do
    source = %{"in" => "steps", "id" => "first", "output" => "body", "path" => "a"}

    pipeline =
      create_pipeline(tenant, [transform("first"), transform("second", %{"source" => source})])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline-step-before-0-loc-source-in optgroup")

    assert has_element?(
             view,
             "#pipeline-step-before-1-loc-source-in option[selected][value='steps:first:body']"
           )

    refute has_element?(view, "#pipeline-step-before-1-loc-target-in optgroup")
    assert has_element?(view, "#pipeline-step-before-1-loc-source-address[value='a']")
    assert has_element?(view, "#pipeline-step-read-first-body")
  end

  test "a script's named values are offered as the key of its outputs", %{
    conn: conn,
    tenant: tenant
  } do
    script = %{
      "id" => "calc",
      "plugin" => "script",
      "settings" => %{
        "direction" => "request",
        "source" => "outputs.order_id = 1\noutputs.priority = true\nreturn nil"
      }
    }

    source = %{"in" => "steps", "id" => "calc", "output" => "outputs", "key" => "order_id"}
    pipeline = create_pipeline(tenant, [script, transform("second", %{"source" => source})])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    key = "#pipeline-step-before-1-loc-source-key"
    assert has_element?(view, "#{key}[value='order_id']")
    assert has_element?(view, ~s|#{key}[data-suggestions='["order_id","priority"]']|)
  end
end
