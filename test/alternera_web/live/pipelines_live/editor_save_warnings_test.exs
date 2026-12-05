defmodule AlterneraWeb.PipelinesLive.EditorSaveWarningsTest do
  @moduledoc """
  A save's warnings (`Pipelines.Changes.ValidateDeclarations`, handed back
  by `Editing.Session.commit/3`) reach the user: above the flow's Save bar
  until the next save, and in the notice a new pipeline's flow opens with.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline

  @warning "parameter region is declared and no step reads it"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Save Warnings #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        name: "Ada",
        email: "save_warnings_#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Warned Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "warned.example.com",
        before: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]
            }
          }
        ]
      })
      |> Ash.create!(actor: user)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  # A parameter no step reads: the save warns about it.
  defp declare_region(view) do
    view |> element("#pipeline-parameters-add") |> render_click()

    view
    |> element("#pipeline-parameter-0-name")
    |> render_change(%{
      "_target" => ["parameters", "0", "name"],
      "parameters" => %{"0" => %{"name" => "region"}}
    })
  end

  defp save(view, params \\ %{}),
    do: view |> form("#pipeline-editor-form") |> render_submit(params)

  test "a save with a warning shows it above the Save bar and keeps the editor open",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "#pipeline-flow-parallel-save-warnings")

    declare_region(view)
    save(view)

    assert has_element?(view, "#pipeline-editor-form")
    assert has_element?(view, "#pipeline-flow-parallel-save-warnings", "Saved with 1 warning")

    assert has_element?(
             view,
             "#pipeline-flow-parallel-save-warning-0[data-save-warning]",
             @warning
           )

    refute has_element?(view, "#pipeline-flow-parallel-save-warning-1")
  end

  test "the next save without warnings removes them", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    declare_region(view)
    save(view)
    assert has_element?(view, "#pipeline-flow-parallel-save-warnings")

    view |> element("#pipeline-parameter-0-remove") |> render_click()
    save(view)

    assert has_element?(view, "#pipeline-editor-form")
    refute has_element?(view, "#pipeline-flow-parallel-save-warnings")
  end

  test "a new pipeline's warnings come with the flow it opens in",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/new/flow?pipeline_layout=parallel")

    declare_region(view)

    view
    |> element("#pipeline-add-step-implementation")
    |> render_change(%{
      "_target" => ["add_step", "implementation"],
      "add_step" => %{"implementation" => "upstream"}
    })

    view
    |> element("#pipeline-editor-form")
    |> render_submit(%{
      "pipeline" => %{
        "name" => "New warned",
        "host_pattern" => "new-warned.example.com",
        "priority" => "5",
        "enabled" => "true"
      }
    })

    created = find_new(ctx.tenant)

    path = "/pipelines/#{created.id}/flow?pipeline_layout=parallel"
    assert {^path, %{"info" => info}} = assert_redirect(view)
    assert info =~ "Saved with 1 warning: " <> @warning
  end

  defp find_new(tenant) do
    Pipeline
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.find(&(&1.name == "New warned"))
  end
end
