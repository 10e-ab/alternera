defmodule AlterneraProxyWeb.PipelinesLive.ParametersPanelTest do
  @moduledoc """
  The pipeline editor's Parameters panel (spec 059 FR-008, scenario 9):
  rows of name, kind, type, required, default, description and (for a
  json parameter) a stored schema's name, stored in
  the pipeline's `parameters` on save (a new row is an input parameter);
  "Declare from the steps" adds the inputs the steps read as optional
  text parameters; while the declaration is not empty, a line names the
  inputs read and not declared; a save refused on `parameters` shows
  under the panel.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schema

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Parameters Panel #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "parameters_panel_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # A pipeline whose steps read `name` and `lang`, declaring nothing.
  defp greeting(tenant) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Greeting #{System.unique_integer([:positive])}",
        host_pattern: "greeting.example.com",
        priority: 50,
        before: [
          %{
            "id" => "stamp",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [
                %{"type" => "headers", "set" => %{"X-Greet" => "${input.name} ${input.lang}"}}
              ]
            }
          }
        ],
        implementation: [%{"id" => "next", "type" => "continue"}],
        after: []
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp set_field(view, index, field, value) do
    view
    |> element("#pipeline-parameter-#{index}-#{field}")
    |> render_change(%{
      "_target" => ["parameters", "#{index}", field],
      "parameters" => %{"#{index}" => %{field => value}}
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

  test "the panel edits the rows and save stores them", %{conn: conn, tenant: tenant} do
    pipeline = greeting(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-parameters-empty")

    view |> element("#pipeline-parameters-add") |> render_click()
    view |> element("#pipeline-parameters-add") |> render_click()
    view |> element("#pipeline-parameters-add") |> render_click()
    assert has_element?(view, "#pipeline-parameter-2-row")

    set_field(view, 0, "name", "name")
    set_field(view, 0, "required", "true")
    set_field(view, 0, "description", "the name to greet")
    # A required parameter has no default.
    refute has_element?(view, "#pipeline-parameter-0-default")

    set_field(view, 1, "name", "spare")
    set_field(view, 2, "name", "lang")
    set_field(view, 2, "default", "en")
    set_field(view, 2, "description", "sv, de or en")

    view |> element("#pipeline-parameter-1-remove") |> render_click()
    refute has_element?(view, "#pipeline-parameter-2-row")
    assert has_element?(view, "#pipeline-parameter-1-name[value='lang']")

    save(view, pipeline)

    assert stored(pipeline, tenant).parameters == [
             %{
               "name" => "name",
               "required" => true,
               "type" => "text",
               "kind" => "input",
               "description" => "the name to greet"
             },
             %{
               "name" => "lang",
               "required" => false,
               "type" => "text",
               "default" => "en",
               "kind" => "input",
               "description" => "sv, de or en"
             }
           ]
  end

  test "ticking Required hides the default, unticking gives it back, save drops it", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = greeting(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-parameters-declare") |> render_click()
    set_field(view, 0, "default", "en")

    set_field(view, 0, "required", "true")
    refute has_element?(view, "#pipeline-parameter-0-default")

    set_field(view, 0, "required", "false")
    assert has_element?(view, "#pipeline-parameter-0-default[value='en']")

    set_field(view, 0, "required", "true")
    save(view, pipeline)

    assert [%{"required" => true} = first | _] = stored(pipeline, tenant).parameters
    refute Map.has_key?(first, "default")
  end

  test "a json parameter takes a stored schema's name, and save keeps it", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, _schema} =
      Schema.create(
        %{tenant_id: tenant.id, name: "greet/Options", body: %{"type" => "object"}},
        authorize?: false,
        tenant: tenant.id
      )

    pipeline = greeting(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # name and lang, the inputs the steps read; then options.
    view |> element("#pipeline-parameters-declare") |> render_click()
    view |> element("#pipeline-parameters-add") |> render_click()
    set_field(view, 2, "name", "options")
    refute has_element?(view, "#pipeline-parameter-2-schema")

    set_field(view, 2, "type", "json")
    set_field(view, 2, "schema", " greet/Options ")
    assert has_element?(view, "#pipeline-parameter-2-schema[value='greet/Options']")

    save(view, pipeline)

    assert [_, _, %{"type" => "json", "schema" => "greet/Options"}] =
             stored(pipeline, tenant).parameters

    # A text parameter has no schema: changing the type drops it on save.
    set_field(view, 2, "type", "text")
    refute has_element?(view, "#pipeline-parameter-2-schema")
    save(view, pipeline)
    assert [_, _, %{"type" => "text"} = row] = stored(pipeline, tenant).parameters
    refute Map.has_key?(row, "schema")
  end

  test "Declare from the steps adds each input read as an optional text parameter", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = greeting(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-parameters-declare") |> render_click()

    assert has_element?(view, "#pipeline-parameter-0-name[value='lang']")
    assert has_element?(view, "#pipeline-parameter-1-name[value='name']")
    refute has_element?(view, "#pipeline-parameter-0-required[checked]")
    assert has_element?(view, "#pipeline-parameter-0-kind option[value='input'][selected]")
    assert has_element?(view, "#pipeline-parameter-0-type option[value='text'][selected]")
    refute has_element?(view, "#pipeline-parameter-2-row")
    refute has_element?(view, "#pipeline-parameters-undeclared")

    save(view, pipeline)

    assert stored(pipeline, tenant).parameters == [
             %{
               "name" => "lang",
               "required" => false,
               "type" => "text",
               "kind" => "input",
               "description" => ""
             },
             %{
               "name" => "name",
               "required" => false,
               "type" => "text",
               "kind" => "input",
               "description" => ""
             }
           ]
  end

  test "a line names the inputs the steps read and the declaration lacks", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = greeting(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # Nothing declared: the pipeline takes any input, no line.
    refute has_element?(view, "#pipeline-parameters-undeclared")

    view |> element("#pipeline-parameters-add") |> render_click()
    assert has_element?(view, "#pipeline-parameters-undeclared", "Reads lang, name, not declared")

    set_field(view, 0, "name", "name")
    assert has_element?(view, "#pipeline-parameters-undeclared", "Reads lang, not declared")

    # Only the missing one is added.
    view |> element("#pipeline-parameters-declare") |> render_click()
    assert has_element?(view, "#pipeline-parameter-1-name[value='lang']")
    refute has_element?(view, "#pipeline-parameter-2-row")
    refute has_element?(view, "#pipeline-parameters-undeclared")
  end

  test "a save refused on the parameters shows under the panel", %{conn: conn, tenant: tenant} do
    pipeline = greeting(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-parameters-declare") |> render_click()
    set_field(view, 0, "type", "number")
    set_field(view, 0, "default", "abc")

    save(view, pipeline)

    assert has_element?(view, "#pipeline-parameters-errors", "is not a number")
    assert stored(pipeline, tenant).parameters == []
  end
end
