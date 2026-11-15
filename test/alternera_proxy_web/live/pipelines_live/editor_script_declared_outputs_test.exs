defmodule AlterneraProxyWeb.PipelinesLive.EditorScriptDeclaredOutputsTest do
  @moduledoc """
  A Script step's declared named values in its editor
  (`Script.Editor`, **Named values**): Declare these fills the list from
  what the source assigns, an entry's fields edit it, Declare a named
  value adds one and the trash removes it (the last one gone, the step
  declares nothing); a Copy row's name is suggested from the list; an
  entry the source assigns nowhere and a name it assigns undeclared are
  pointed out, and Fill from the script adds the latter; one of each is
  offered as a rename. Renaming an entry takes the steps that read it and
  the script's own assignments along. A refused entry's message stands
  under it.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  @card "pipeline-step-after-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Script Declared #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "script_declared_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp pipeline(ctx, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: ctx.tenant.id,
        name: "Script Declared #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50,
        on_send: [
          %{
            "plugin" => "script",
            "settings" =>
              Map.merge(
                %{
                  "language" => "lua",
                  "source" => "outputs.total = 1\noutputs.count = 2\nreturn nil"
                },
                settings
              )
          }
        ]
      }),
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.create!(tenant: ctx.tenant.id)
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

  defp stored(ctx, pipeline) do
    %{response: [%{"settings" => settings}]} =
      Pipeline
      |> Ash.get!(pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      |> Flow.split()

    settings
  end

  defp change(view, at, field, value) do
    name = "#{@card}-declared-#{at}-#{field}"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => value})
  end

  defp type_source(view, source) do
    name = "#{@card}-source"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => source})
  end

  test "Declare these fills the list from the source; fields edit it; it is saved", ctx do
    pipeline = pipeline(ctx, %{})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@card}-named-total")
    refute has_element?(view, "##{@card}-declared")

    view |> element("##{@card}-declare") |> render_click()

    assert has_element?(view, "##{@card}-declared-0-name[value='total']")
    assert has_element?(view, "##{@card}-declared-1-name[value='count']")
    refute has_element?(view, "##{@card}-declared-fill")

    # Each entry a box, its fields captioned as the parameters' are.
    assert has_element?(view, "##{@card}-declared-0.alternera-field-group")

    for {field, caption} <- [{"name", "Name"}, {"type", "Type"}, {"description", "Description"}] do
      assert has_element?(
               view,
               "##{@card}-declared-0 label[for='#{@card}-declared-0-#{field}']",
               caption
             )
    end

    change(view, 0, "type", "number")
    change(view, 0, "description", "The order's total")
    save(view, pipeline)

    assert stored(ctx, pipeline)["outputs"] == [
             %{"name" => "total", "type" => "number", "description" => "The order's total"},
             %{"name" => "count", "type" => "text", "description" => ""}
           ]
  end

  test "Copy rows are offered the declared names", ctx do
    pipeline = pipeline(ctx, %{"outputs" => [%{"name" => "declared_only"}]})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("##{@card}-to-add-named") |> render_click()

    assert has_element?(view, ~s(##{@card}-to-1-key[data-suggestions*='"declared_only"']))
    refute has_element?(view, ~s(##{@card}-to-1-key[data-suggestions*='"total"']))
  end

  test "disagreements are pointed out; Fill from the script adds the undeclared", ctx do
    pipeline =
      pipeline(ctx, %{
        "source" => "outputs.total = 1\noutputs.count = 2\noutputs.extra = 3\nreturn nil",
        "outputs" => [%{"name" => "total"}, %{"name" => "gone"}]
      })

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "##{@card}-declared-rename")
    assert has_element?(view, "##{@card}-declared-1-unassigned")
    refute has_element?(view, "##{@card}-declared-0-unassigned")
    assert view |> element("##{@card}-undeclared") |> render() =~ "count"

    view |> element("##{@card}-declared-fill") |> render_click()

    assert has_element?(view, "##{@card}-declared-2-name[value='count']")
    assert has_element?(view, "##{@card}-declared-3-name[value='extra']")
    refute has_element?(view, "##{@card}-undeclared")
  end

  test "a declared name field suggests the names the script sets and the list lacks", ctx do
    pipeline =
      pipeline(ctx, %{
        "source" => "outputs.total = 1\noutputs.count = 2\nreturn nil",
        "outputs" => [%{"name" => "total"}]
      })

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    name = "##{@card}-declared-0-name"
    assert has_element?(view, ~s(#{name}[data-suggestions*='"count"']))
    refute has_element?(view, ~s(#{name}[data-suggestions*='"total"']))
  end

  test "renaming an entry takes the readers and the script along; saved so", ctx do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: ctx.tenant.id,
          name: "Script Declared #{System.unique_integer([:positive])}",
          host_pattern: "api.example.com",
          priority: 50,
          on_send: [
            %{
              "id" => "calc",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => "outputs.total = 1\nreturn nil",
                "outputs" => [%{"name" => "total"}]
              }
            },
            %{
              "id" => "lua",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => "return tostring(steps.calc.outputs.total)"
              }
            }
          ]
        }),
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.create!(tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    change(view, 0, "name", "sum")
    save(view, pipeline)

    %{response: [calc, lua]} =
      Pipeline
      |> Ash.get!(pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      |> Flow.split()

    assert calc["settings"]["source"] == "outputs.sum = 1\nreturn nil"
    assert [%{"name" => "sum"}] = calc["settings"]["outputs"]
    assert lua["settings"]["source"] == "return tostring(steps.calc.outputs.sum)"
  end

  test "the script assigning one name for one declared offers the rename", ctx do
    pipeline = pipeline(ctx, %{"outputs" => [%{"name" => "total"}, %{"name" => "gone"}]})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # `count` assigned, `gone` declared: one of each.
    assert view |> element("##{@card}-declared-rename") |> render() =~ "count"
    refute has_element?(view, "##{@card}-undeclared")

    view |> element("##{@card}-declared-rename-button") |> render_click()

    assert has_element?(view, "##{@card}-declared-1-name[value='count']")
    refute has_element?(view, "##{@card}-declared-rename")
  end

  test "add and remove; the last one removed declares nothing", ctx do
    pipeline = pipeline(ctx, %{"outputs" => [%{"name" => "total"}]})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("##{@card}-declared-add") |> render_click()
    assert has_element?(view, "##{@card}-declared-1-name[value='']")

    # A name that is no Lua name is refused under its entry as it is typed.
    assert view |> element("##{@card}-declared-1-error") |> render() =~ "The name is empty"
    change(view, 1, "name", "2nd")
    assert view |> element("##{@card}-declared-1-error") |> render() =~ "A name needs a letter"
    change(view, 1, "name", "fine")
    refute has_element?(view, "##{@card}-declared-1-error")
    change(view, 1, "name", "2nd")
    assert has_element?(view, "##{@card}-declared-1-name.alternera-input-error")

    view |> element("##{@card}-declared-1-remove") |> render_click()
    view |> element("##{@card}-declared-0-remove") |> render_click()

    refute has_element?(view, "##{@card}-declared")
    assert has_element?(view, "##{@card}-declare")

    type_source(view, "outputs.total = 3\nreturn nil")
    save(view, pipeline)
    refute Map.has_key?(stored(ctx, pipeline), "outputs")
  end
end
