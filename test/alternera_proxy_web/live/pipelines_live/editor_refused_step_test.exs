defmodule AlterneraProxyWeb.PipelinesLive.EditorRefusedStepTest do
  @moduledoc """
  Settings a plugin refuses reach the user through the pipeline editor: the
  resource refuses the save with "step N: <plugin message>"
  (`Pipelines.Changes.ValidateSteps`), and the editor shows the plugin's own
  message under the step at position N, a notice above the form, and
  nothing at the other steps. Nothing is stored.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    tenant = create_tenant(%{name: "Refused Step Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "refused_step_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Refused Step Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "refused.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => plugin}
    })
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  test "a Configuration timeout out of range is shown at its step with the plugin's message",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view, "rewrite")
    add_step(view, "configuration")

    name = "pipeline-step-before-1-timeout-ms"

    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => "5"})

    capture_log(fn -> save(view, pipeline) end)

    errors = view |> element("#pipeline-step-before-1-errors") |> render()
    assert errors =~ "Unreadable configuration value(s): timeout_ms=5"
    # The position is where the message is shown, not a prefix on it.
    refute errors =~ "step 2:"

    refute has_element?(view, "#pipeline-step-before-0-errors")
    assert render(view) =~ "The pipeline was not saved: a step needs attention."

    stored = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
    assert stored.before == pipeline.before
    assert stored.implementation == pipeline.implementation
    assert stored.after == pipeline.after
  end
end
