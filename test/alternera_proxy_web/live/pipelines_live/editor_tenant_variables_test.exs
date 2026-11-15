defmodule AlterneraProxyWeb.PipelinesLive.EditorTenantVariablesTest do
  @moduledoc """
  The editor's notes on tenant variables: a reference to a name the
  tenant does not define is listed above the form (the save is not
  refused), one to a defined variable is not, and the Steps column says
  how settings reference variables while licensing covers them.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Vars Tenant #{System.unique_integer([:positive])}"})
    create_variable(tenant.id, "ENV", "staging", secret: false)

    user =
      create_user(%{
        email: "vars_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp header_step(value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => value}}]}
    }

  defp create_pipeline(tenant, on_receive) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Vars #{System.unique_integer([:positive])}",
        host_pattern: "vars.example.com",
        priority: 50,
        on_receive: on_receive
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  test "a reference to a name the tenant does not define is listed", ctx do
    pipeline = create_pipeline(ctx.tenant, [header_step("{{NOT_DEFINED}} {{ENV}}")])

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-editor-variable-warnings", "{{NOT_DEFINED}}")
    refute has_element?(view, "#pipeline-editor-variable-warnings", "{{ENV}}")
  end

  test "references the tenant all defines show no warning", ctx do
    pipeline = create_pipeline(ctx.tenant, [header_step("{{ENV}}")])

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline-editor-variable-warnings")
  end

  test "removing the step that references an undefined name clears the warning", ctx do
    pipeline = create_pipeline(ctx.tenant, [header_step("{{NOT_DEFINED}}")])

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "#pipeline-editor-variable-warnings")

    view
    |> element("#pipeline-step-before-0 button[phx-click='remove_node']")
    |> render_click()

    refute has_element?(view, "#pipeline-editor-variable-warnings")
  end

  test "the Steps column says how settings reference variables", ctx do
    pipeline = create_pipeline(ctx.tenant, [])

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-steps-variables-hint", "{{secret.NAME}}")

    assert has_element?(
             view,
             "#pipeline-steps-variables-hint a[data-help-topic=pipeline_variables]"
           )
  end
end
