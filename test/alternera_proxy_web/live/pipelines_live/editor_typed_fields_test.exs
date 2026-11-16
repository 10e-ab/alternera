defmodule AlterneraProxyWeb.PipelinesLive.EditorTypedFieldsTest do
  @moduledoc """
  A condition or label edit rebuilds the editor's form. It used to rebuild
  it from the pipeline the editor opened on, so a name or host pattern typed
  but not saved yet reverted on screen, and Save then stored the reverted
  value. The form now keeps what was typed (`validate` keeps the params).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()
    # A user created with a current tenant is that tenant's admin.
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Original",
          host_pattern: "old.example.com",
          priority: 50,
          conditions: [%{"type" => "method", "value" => "GET"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp type_fields(view) do
    view
    |> form("form[phx-submit='save']", %{
      "pipeline" => %{"name" => "Typed", "host_pattern" => "new.example.com", "priority" => "50"}
    })
    |> render_change()
  end

  defp field_value(view, id) do
    view
    |> element("##{id}")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("value")
    |> List.first()
  end

  test "adding a condition keeps the typed name and host pattern, and Save stores them",
       %{conn: conn, pipeline: pipeline, tenant: tenant} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    type_fields(view)

    view
    |> element("#pipeline-add-condition-picker")
    |> render_change(%{"condition_type" => "path"})

    assert field_value(view, "pipeline_name") == "Typed"
    assert field_value(view, "pipeline_host_pattern") == "new.example.com"

    view |> form("form[phx-submit='save']") |> render_submit()

    saved = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
    assert saved.name == "Typed"
    assert saved.host_pattern == "new.example.com"
    assert length(saved.conditions) == 2
  end

  test "removing a condition keeps the typed host pattern", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    type_fields(view)

    view
    |> element("button[aria-label='Remove condition']")
    |> render_click()

    assert field_value(view, "pipeline_host_pattern") == "new.example.com"
  end

  # The typed values are the pipeline's draft (feature 055): opening it
  # again shows them, unsaved, until they are saved or discarded.
  test "opening the pipeline again shows the typed values as its draft", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    type_fields(view)

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert field_value(view, "pipeline_host_pattern") == "new.example.com"
    assert has_element?(view, "#editing-draft-note")
  end
end
