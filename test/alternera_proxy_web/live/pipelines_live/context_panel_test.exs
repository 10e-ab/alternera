defmodule AlterneraProxyWeb.PipelinesLive.ContextPanelTest do
  @moduledoc """
  The pipeline editor's Context panel (spec 063 FR-020, T046): rows of
  name, type and description, stored normalized in the pipeline's
  `context` on save; a line names the context the steps write and the
  panel does not declare, and a save refused on `context` shows under the
  panel. The nesting lists show the context a wrapper declares, the names
  this pipeline reads marked, and on a wrapper the names each endpoint
  reads.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Context Panel #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "context_panel_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  @continue %{"id" => "next", "type" => "continue"}

  # A Before script writing `request_id` from the request header `x-id`.
  @write_request_id %{
    "id" => "request-id",
    "plugin" => "script",
    "settings" => %{
      "language" => "lua",
      "source" => ~s|return req.headers["x-id"]|,
      "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => "request_id"}}]
    }
  }

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Context #{System.unique_integer([:positive])}",
          host_pattern: "context.example.com",
          priority: 50,
          before: [],
          implementation: [@continue],
          after: []
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp set_field(view, index, field, value) do
    view
    |> element("#pipeline-context-#{index}-#{field}")
    |> render_change(%{
      "_target" => ["context", "#{index}", field],
      "context" => %{"#{index}" => %{field => value}}
    })
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => to_string(pipeline.priority)
      }
    })
    |> render_submit()
  end

  test "the panel edits the rows and save stores them normalized", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-context-empty")
    assert has_element?(view, "#pipeline-context a[data-help-topic=pipeline_context]")

    view |> element("#pipeline-context-add") |> render_click()
    view |> element("#pipeline-context-add") |> render_click()
    assert has_element?(view, "#pipeline-context-1-row")

    set_field(view, 0, "name", " request_id ")
    set_field(view, 0, "description", "the request's id")
    set_field(view, 1, "name", "arrived")
    set_field(view, 1, "type", "number")
    assert has_element?(view, "#pipeline-context-1-type option[value='number'][selected]")

    view |> element("#pipeline-context-0-remove") |> render_click()
    assert has_element?(view, "#pipeline-context-0-name[value='arrived']")
    refute has_element?(view, "#pipeline-context-1-row")

    view |> element("#pipeline-context-add") |> render_click()
    set_field(view, 1, "name", " request_id ")
    set_field(view, 1, "description", "the request's id")

    save(view, pipeline)

    assert stored(pipeline, tenant).context == [
             %{"name" => "arrived", "type" => "number", "description" => ""},
             %{"name" => "request_id", "type" => "text", "description" => "the request's id"}
           ]
  end

  test "a line names a written name the panel does not declare, and save refuses it", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{
        context: [%{"name" => "request_id", "type" => "text"}],
        before: [@write_request_id]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-context-0-name[value='request_id']")
    refute has_element?(view, "#pipeline-context-undeclared")

    view |> element("#pipeline-context-0-remove") |> render_click()
    assert has_element?(view, "#pipeline-context-undeclared", "request_id")

    save(view, pipeline)

    # The refusal names the writing step, so it shows at the step.
    assert has_element?(view, "[id$='-errors']", "which this pipeline does not declare")

    assert stored(pipeline, tenant).context == [
             %{"name" => "request_id", "type" => "text", "description" => ""}
           ]
  end

  test "a save refused on the declaration shows under the panel", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-context-add") |> render_click()
    view |> element("#pipeline-context-add") |> render_click()
    set_field(view, 0, "name", "request_id")
    set_field(view, 1, "name", "request_id")

    save(view, pipeline)

    assert has_element?(view, "#pipeline-context-errors", "declared twice")
    assert stored(pipeline, tenant).context in [nil, []]
  end

  test "the nesting rows show the context a wrapper declares and an endpoint reads", %{
    conn: conn,
    tenant: tenant
  } do
    owner =
      create_pipeline(tenant, %{
        name: "owner",
        priority: 10,
        context: [
          %{"name" => "request_id", "type" => "text"},
          %{"name" => "arrived", "type" => "number"}
        ],
        before: [@write_request_id]
      })

    endpoint =
      create_pipeline(tenant, %{
        name: "endpoint",
        priority: 100,
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "id=${context.request_id}"}
          }
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{endpoint.id}/flow?pipeline_layout=parallel")

    wrapper = "#pipeline-nesting-wrapper-#{owner.id}"
    assert has_element?(view, "#{wrapper}-context-request_id[data-reads='true']")
    assert has_element?(view, "#{wrapper}-context-arrived[data-reads='false']")

    {:ok, view, _html} = live(conn, "/pipelines/#{owner.id}/flow?pipeline_layout=parallel")

    inner = "#pipeline-nesting-inner-#{endpoint.id}"
    assert has_element?(view, "#{inner}-reads-request_id")
    refute has_element?(view, "#{inner}-reads-arrived")
  end
end
