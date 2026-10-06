defmodule ReactiveProxyWeb.PipelinesLive.EditorScriptStepTest do
  @moduledoc """
  The Script step editor (`PipelinesLive.Plugins.ScriptEditor`) in the
  pipeline editor: the source with its compile check, a refused save shown
  at the step with its line, a valid script saved, and the "Try it" panel
  running the current source on a sample through the sandboxed path.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Script Step Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "script_step_#{System.unique_integer([:positive])}@example.com",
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
          name: "Script Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "script.example.com",
          priority: 50
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp stored_steps(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id).steps

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    view
    |> element("#pipeline-add-step-picker")
    |> render_change(%{"step_plugin" => "script"})

    view
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp try_it(view) do
    view |> element("#pipeline-step-0-try-run") |> render_click()
    render_async(view)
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

  test "adding a Script step mounts its editor, Lua fixed", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(view, "#pipeline-step-0 [data-step-editor='script']")
    assert has_element?(view, "#pipeline-step-0-direction")
    assert has_element?(view, "#pipeline-step-0-language", "Lua")
    assert view |> element("#pipeline-step-0-source") |> render() =~ "return payload"
  end

  test "a syntax error is shown with its line, as typed and on save", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    capture_log(fn ->
      type_into(view, "pipeline-step-0-source", "local x = 1\nreturn x +\nend\n")
    end)

    assert view |> element("#pipeline-step-0-check") |> render() =~
             ~r/Script does not compile: line \d+/

    capture_log(fn -> save(view, pipeline) end)

    assert view |> element("#pipeline-step-0-errors") |> render() =~
             ~r/Script does not compile: line \d+/

    assert stored_steps(pipeline, tenant) == []
  end

  test "a valid script is saved with its direction and language", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    source = "return obj(\"id\", payload.Id)\n"

    type_into(view, "pipeline-step-0-direction", "response")
    type_into(view, "pipeline-step-0-source", source)
    refute has_element?(view, "#pipeline-step-0-check")

    save(view, pipeline)

    assert stored_steps(pipeline, tenant) == [
             %{
               "id" => "script-1",
               "plugin" => "script",
               "settings" => %{
                 "direction" => "response",
                 "language" => "lua",
                 "source" => source
               }
             }
           ]
  end

  test "Try it runs the current source on the sample", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    type_into(view, "pipeline-step-0-source", "return obj(\"id\", payload.Id, \"n\", 2)\n")
    type_into(view, "pipeline-step-0-sample", ~s({"Id": 7, "Other": true}))

    html = try_it(view)
    assert has_element?(view, "#pipeline-step-0-try-output[data-try-result='ok']")

    output =
      view
      |> element("#pipeline-step-0-try-output pre")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    assert Jason.decode!(output) == %{"id" => 7, "n" => 2}
    assert html =~ "New body"
  end

  test "Try it shows why a failing script leaves the body or fails the step", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    type_into(view, "pipeline-step-0-sample", ~s({"a": 1}))

    type_into(view, "pipeline-step-0-source", "error(\"boom\")\n")
    capture_log(fn -> try_it(view) end)
    assert view |> element("#pipeline-step-0-try-skip") |> render() =~ "boom"

    type_into(view, "pipeline-step-0-source", "return function() end\n")
    capture_log(fn -> try_it(view) end)

    assert view |> element("#pipeline-step-0-try-error") |> render() =~
             "cannot be written as JSON"

    type_into(view, "pipeline-step-0-source", "return payload\n")
    type_into(view, "pipeline-step-0-sample", "not json")
    capture_log(fn -> try_it(view) end)
    assert view |> element("#pipeline-step-0-try-skip") |> render() =~ "not JSON"
  end
end
