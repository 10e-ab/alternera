defmodule AlterneraWeb.PipelinesLive.EditorBodyTransformationsOnTest do
  @moduledoc """
  With the tenant's body transformations on, a Transform step with a body
  action carries no note. The note with them off, and the rest of the
  editor's body transformations, are in `EditorBodyTransformationsTest`.

  async: false — the editor reads the body transformations setting from
  the application-wide settings cache. An async test gets a cache instance
  of its own, which the LiveView process does not see.
  """

  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        name: "Pipeline Body Tx On Tenant #{System.unique_integer([:positive])}",
        body_transformations_enabled: false
      })

    user =
      create_user(%{
        email: "pipeline_body_tx_on_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "with body transformations on, shows no note", %{conn: conn, tenant: tenant} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: tenant.id,
          name: "Body Tx Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "api.example.com",
          priority: 50,
          conditions: [%{"type" => "method", "value" => "POST"}],
          on_receive: [
            %{
              "plugin" => "transform",
              "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
            }
          ],
          on_send: [%{"plugin" => "transform", "settings" => %{"actions" => []}}]
        }),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    # The cache entry is what the editor reads; write it last, after every
    # other write of the setup.
    update_tenant_and_sync(tenant, %{body_transformations_enabled: true})

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline-step-before-0-body-transformation-off-note")
    refute render(view) =~ "holds it in memory"
  end
end
