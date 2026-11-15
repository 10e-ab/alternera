defmodule AlterneraProxyWeb.PipelinesLive.EditorLabelsTest do
  @moduledoc """
  Label edits on a saved pipeline (add, remove, change a value) are made
  outside the pipeline form, on the editor's state; Save must write them.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Labelled #{System.unique_integer([:positive])}",
          host_pattern: "labels.example.test",
          priority: 100,
          enabled: true,
          labels: %{"env" => "prod", "team" => "core"}
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline}
  end

  defp stored(pipeline),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: pipeline.tenant_id)

  test "adding, removing and changing labels on a saved pipeline are written on Save",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view
    |> element("button[phx-click='add_label']")
    |> render_click(%{"key" => "owner", "value" => "ops"})

    view |> element("button[aria-label='Remove label env']") |> render_click()

    view
    |> element("input[name='label_value_team']")
    |> render_blur(%{"key" => "team", "value" => "edge"})

    view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})

    assert stored(pipeline).labels == %{"owner" => "ops", "team" => "edge"}
  end

  # What the browser sends: each field's text on its blur, then Add's
  # click, which carries the button's own `value` (empty) as LiveView puts
  # an element's value in its click.
  test "a label typed into the new row keeps its value when Add is clicked",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("input[name='key']") |> render_blur(%{"value" => "owner"})
    view |> element("input[name='value']") |> render_blur(%{"value" => "ops"})
    view |> element("button[phx-click='add_label']") |> render_click(%{"value" => ""})

    assert has_element?(view, "input[name='label_value_owner'][value='ops']")

    view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})

    assert stored(pipeline).labels == %{"env" => "prod", "team" => "core", "owner" => "ops"}
  end

  test "removing the last label writes no labels", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("button[aria-label='Remove label env']") |> render_click()
    view |> element("button[aria-label='Remove label team']") |> render_click()
    view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})

    assert stored(pipeline).labels == %{}
  end
end
