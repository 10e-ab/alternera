defmodule AlterneraProxyWeb.PipelinesLive.EditorSaveWarningsTest do
  @moduledoc """
  A save's warnings (`Pipelines.Changes.ValidateDeclarations`, handed back
  by `Editing.Session.commit/3`) reach the user: kept open, above the Save
  bar until the next save; saved and closed, as a warning notification.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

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
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    refute has_element?(view, "#pipeline-save-warnings")

    declare_region(view)
    save(view)

    assert has_element?(view, "#pipeline-editor-form")
    assert has_element?(view, "#pipeline-save-warnings", "Saved with 1 warning")
    assert has_element?(view, "#pipeline-save-warning-0[data-save-warning]", @warning)
    refute has_element?(view, "#pipeline-save-warning-1")
  end

  test "the next save without warnings removes them", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")

    declare_region(view)
    save(view)
    assert has_element?(view, "#pipeline-save-warnings")

    view |> element("#pipeline-parameter-0-remove") |> render_click()
    save(view)

    assert has_element?(view, "#pipeline-editor-form")
    refute has_element?(view, "#pipeline-save-warnings")
  end

  test "Save and close with a warning puts a warning notification on the page",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")

    declare_region(view)
    save(view, %{"close" => "true"})

    # Closing patches back to the list (the modal stack keeps the page), so
    # the notifications reach this page as its toasts.
    assert_patch(view, "/pipelines")

    assert_push_event(view, "notification", %{
      type: "warning",
      message: "Saved with 1 warning: " <> @warning
    })

    assert_push_event(view, "notification", %{
      type: "success",
      message: "Pipeline updated successfully"
    })
  end

  test "a new pipeline saved and kept open shows its warnings in the editor it reopens in",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/new")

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

    assert_patch(view, "/pipelines/#{created.id}/edit")
    assert has_element?(view, "#pipeline-editor-form")
    assert has_element?(view, "#pipeline-save-warning-0", @warning)
  end

  defp find_new(tenant) do
    Pipeline
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.find(&(&1.name == "New warned"))
  end
end
