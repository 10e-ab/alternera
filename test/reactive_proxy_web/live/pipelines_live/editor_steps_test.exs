defmodule ReactiveProxyWeb.PipelinesLive.EditorStepsTest do
  @moduledoc """
  The step list of the pipeline editor: steps are added from the installed
  plugins, reordered and removed; each step renders its plugin's editor; a
  save the resource refuses shows its message at the step it names; and a
  licence-gated plugin is absent from the picker when it is not licensed.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Steps Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "steps_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Steps Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "steps.example.com",
          priority: 50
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

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-picker")
    |> render_change(%{"step_plugin" => plugin})
  end

  # A text field of a step editor, as the browser reports it while it is
  # typed: the field's own change event, `_target` naming it.
  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp click(view, id), do: view |> element("##{id}") |> render_click()

  defp add_transformation(view, type) do
    view
    |> element("#pipeline-step-0-add-request")
    |> render_change(%{"pipeline-step-0-add-request" => type})
  end

  defp transformation(view, pipeline, tenant) do
    save(view, pipeline)

    [%{"settings" => %{"transformations" => [transformation]}}] = stored(pipeline, tenant).steps
    transformation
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

  defp step_plugins(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-pipeline-step]")
    |> LazyHTML.attribute("data-plugin")
  end

  describe "the Add step picker" do
    test "offers every installed plugin", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-add-step-picker option[value='request_transform']")
      assert has_element?(view, "#pipeline-add-step-picker option[value='response_transform']")
      assert has_element?(view, "#pipeline-add-step-picker option[value='configuration']")
      refute has_element?(view, "#pipeline-add-step-picker option[value='transform']")
    end

    test "adding Request Transform mounts the transform editor for the request side only", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      refute has_element?(view, "#pipeline-step-0")
      add_step(view, "request_transform")

      assert has_element?(view, "#pipeline-step-0[data-plugin='request_transform']")
      assert has_element?(view, "#pipeline-step-0 [data-step-editor='request_transform']")
      assert has_element?(view, "#pipeline-step-0-add-request")
      refute has_element?(view, "#pipeline-step-0-add-response")

      for type <- ~w(protocol host headers path query body) do
        assert has_element?(view, "#pipeline-step-0-add-request option[value='#{type}']")
      end
    end

    test "adding Response Transform mounts the transform editor for the response side only", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "response_transform")

      assert has_element?(view, "#pipeline-step-0[data-plugin='response_transform']")
      assert has_element?(view, "#pipeline-step-0 [data-step-editor='response_transform']")
      assert has_element?(view, "#pipeline-step-0-add-response")
      refute has_element?(view, "#pipeline-step-0-add-request")
      assert has_element?(view, "#pipeline-step-0-add-response option[value='headers']")
      assert has_element?(view, "#pipeline-step-0-add-response option[value='body']")
      refute has_element?(view, "#pipeline-step-0-add-response option[value='path']")
      refute has_element?(view, "#pipeline-step-0-add-response option[value='host']")
    end

    test "adding Configuration mounts the Configuration editor", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "configuration")

      assert has_element?(view, "#pipeline-step-0[data-plugin='configuration']")
      assert has_element?(view, "#pipeline-step-0 [data-step-editor='configuration']")
      assert has_element?(view, "#pipeline-step-0-retry-policy")
      assert has_element?(view, "#pipeline-step-0-timeout-ms")
      assert has_element?(view, "#pipeline-step-0-protocol-preference")
    end

    test "the steps a pipeline stores each render their plugin's editor", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, %{
          steps: [
            %{"plugin" => "configuration", "settings" => %{"retry_policy" => "safe"}},
            %{
              "plugin" => "request_transform",
              "settings" => %{
                "transformations" => [%{"type" => "rewrite", "new_path" => "/v2"}]
              }
            }
          ]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert step_plugins(view) == ["configuration", "request_transform"]
      assert has_element?(view, "#pipeline-step-0-retry-policy option[value='safe'][selected]")
      assert has_element?(view, "#pipeline-step-1 [data-step-editor='request_transform']")
      assert has_element?(view, "#pipeline-step-1-request-0-new_path[value='/v2']")
    end
  end

  describe "ordering and removing" do
    test "move up, move down and remove change the list", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")
      add_step(view, "configuration")
      assert step_plugins(view) == ["request_transform", "configuration"]

      # The first step cannot move up, the last cannot move down.
      assert has_element?(view, "#pipeline-step-0-move-up[disabled]")
      assert has_element?(view, "#pipeline-step-1-move-down[disabled]")

      view |> element("#pipeline-step-1-move-up") |> render_click()
      assert step_plugins(view) == ["configuration", "request_transform"]

      view |> element("#pipeline-step-0-move-down") |> render_click()
      assert step_plugins(view) == ["request_transform", "configuration"]

      view |> element("#pipeline-step-0-remove") |> render_click()
      assert step_plugins(view) == ["configuration"]
    end

    test "the saved steps follow the list order", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")
      add_step(view, "configuration")

      view
      |> element("#pipeline-step-1-retry-policy")
      |> render_change(%{"pipeline-step-1-retry-policy" => "safe"})

      view |> element("#pipeline-step-1-move-up") |> render_click()
      save(view, pipeline)

      assert stored(pipeline, tenant).steps == [
               %{"plugin" => "configuration", "settings" => %{"retry_policy" => "safe"}},
               %{"plugin" => "request_transform", "settings" => %{}}
             ]
    end

    test "a settings change in a step editor is saved with the step", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")

      view
      |> element("#pipeline-step-0-add-request")
      |> render_change(%{"pipeline-step-0-add-request" => "path"})

      type_into(view, "pipeline-step-0-request-0-new_path", "/v2")

      save(view, pipeline)

      assert stored(pipeline, tenant).steps == [
               %{
                 "plugin" => "request_transform",
                 "settings" => %{
                   "transformations" => [%{"type" => "rewrite", "new_path" => "/v2"}]
                 }
               }
             ]
    end

    test "a Response Transform step saves its own list", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "response_transform")

      view
      |> element("#pipeline-step-0-add-response")
      |> render_change(%{"pipeline-step-0-add-response" => "headers"})

      click(view, "pipeline-step-0-response-0-remove-new")
      type_into(view, "pipeline-step-0-response-0-remove-0-name", "Server")
      click(view, "pipeline-step-0-response-0-remove-new")
      type_into(view, "pipeline-step-0-response-0-remove-1-name", "X-Powered-By")

      save(view, pipeline)

      assert stored(pipeline, tenant).steps == [
               %{
                 "plugin" => "response_transform",
                 "settings" => %{
                   "transformations" => [
                     %{
                       "type" => "headers",
                       "add" => %{},
                       "modify" => %{},
                       "remove" => ["Server", "X-Powered-By"]
                     }
                   ]
                 }
               }
             ]
    end

    test "a header row stores its name and value as typed, case kept", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")
      add_transformation(view, "headers")

      click(view, "pipeline-step-0-request-0-add-new")
      type_into(view, "pipeline-step-0-request-0-add-0-name", "X-Mixed-Case")
      type_into(view, "pipeline-step-0-request-0-add-0-value", "1")

      # The inputs keep the text as typed.
      assert has_element?(view, "#pipeline-step-0-request-0-add-0-name[value='X-Mixed-Case']")
      assert has_element?(view, "#pipeline-step-0-request-0-add-0-value[value='1']")

      assert %{"add" => %{"X-Mixed-Case" => "1"}, "modify" => %{}, "remove" => []} =
               transformation(view, pipeline, tenant)
    end

    test "a row without a name stays on screen but is not stored", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")
      add_transformation(view, "headers")

      click(view, "pipeline-step-0-request-0-modify-new")
      type_into(view, "pipeline-step-0-request-0-modify-0-value", "draft")
      click(view, "pipeline-step-0-request-0-modify-new")
      type_into(view, "pipeline-step-0-request-0-modify-1-name", "Accept")
      type_into(view, "pipeline-step-0-request-0-modify-1-value", "text/plain")

      assert has_element?(view, "#pipeline-step-0-request-0-modify-0-value[value='draft']")
      assert has_element?(view, "#pipeline-step-0-request-0-modify-1-name[value='Accept']")

      assert %{"modify" => %{"Accept" => "text/plain"}} = transformation(view, pipeline, tenant)
    end

    test "a row's bin removes it from the stored value", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")
      add_transformation(view, "headers")

      click(view, "pipeline-step-0-request-0-add-new")
      type_into(view, "pipeline-step-0-request-0-add-0-name", "X-A")
      type_into(view, "pipeline-step-0-request-0-add-0-value", "1")
      click(view, "pipeline-step-0-request-0-add-new")
      type_into(view, "pipeline-step-0-request-0-add-1-name", "X-B")
      type_into(view, "pipeline-step-0-request-0-add-1-value", "2")

      click(view, "pipeline-step-0-request-0-add-0-remove")

      # X-B moved up into the first input row.
      assert has_element?(view, "#pipeline-step-0-request-0-add-0-name[value='X-B']")
      refute has_element?(view, "#pipeline-step-0-request-0-add-1-name")

      assert %{"add" => %{"X-B" => "2"} = add} = transformation(view, pipeline, tenant)
      refute Map.has_key?(add, "X-A")
    end

    test "two rows with one name: the last is stored and the first says so", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")
      add_transformation(view, "headers")

      click(view, "pipeline-step-0-request-0-add-new")
      type_into(view, "pipeline-step-0-request-0-add-0-name", "X-A")
      type_into(view, "pipeline-step-0-request-0-add-0-value", "1")
      click(view, "pipeline-step-0-request-0-add-new")
      type_into(view, "pipeline-step-0-request-0-add-1-name", "X-A")
      type_into(view, "pipeline-step-0-request-0-add-1-value", "2")

      assert has_element?(view, "#pipeline-step-0-request-0-add-0-duplicate")
      refute has_element?(view, "#pipeline-step-0-request-0-add-1-duplicate")

      assert %{"add" => %{"X-A" => "2"}} = transformation(view, pipeline, tenant)
    end

    test "query parameter rows store the request side's query transformation", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "request_transform")
      add_transformation(view, "query")

      click(view, "pipeline-step-0-request-0-add-new")
      type_into(view, "pipeline-step-0-request-0-add-0-name", "format")
      type_into(view, "pipeline-step-0-request-0-add-0-value", "json")
      click(view, "pipeline-step-0-request-0-remove-new")
      type_into(view, "pipeline-step-0-request-0-remove-0-name", "debug")

      assert %{
               "type" => "query",
               "add" => %{"format" => "json"},
               "modify" => %{},
               "remove" => ["debug"]
             } = transformation(view, pipeline, tenant)
    end

    test "stored rows are shown as input rows; keys the editor does not edit are kept", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, %{
          steps: [
            %{
              "plugin" => "request_transform",
              "settings" => %{
                "transformations" => [
                  %{
                    "type" => "headers",
                    "add" => %{"X-Env" => "staging"},
                    "set" => %{"X-Set" => "kept"},
                    "remove" => ["Cookie"]
                  }
                ]
              }
            }
          ]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-step-0-request-0-add-0-name[value='X-Env']")
      assert has_element?(view, "#pipeline-step-0-request-0-add-0-value[value='staging']")
      assert has_element?(view, "#pipeline-step-0-request-0-remove-0-name[value='Cookie']")

      click(view, "pipeline-step-0-request-0-remove-0-remove")

      assert %{
               "add" => %{"X-Env" => "staging"},
               "set" => %{"X-Set" => "kept"},
               "remove" => []
             } = transformation(view, pipeline, tenant)
    end
  end

  describe "a refused save" do
    test "shows the message at the step it names", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "configuration")
      add_step(view, "request_transform")

      view
      |> element("#pipeline-step-1-add-request")
      |> render_change(%{"pipeline-step-1-add-request" => "body"})

      name = "pipeline-step-1-request-0-action"

      view
      |> element("##{name}")
      |> render_change(%{"_target" => [name], name => "regex_replace"})

      type_into(view, "pipeline-step-1-request-0-pattern", "(")

      capture_log(fn -> save(view, pipeline) end)

      assert view |> element("#pipeline-step-1-errors") |> render() =~ "does not compile"
      refute has_element?(view, "#pipeline-step-0-errors")
      assert stored(pipeline, tenant).steps == []
    end
  end

  describe "without the Configuration licence feature" do
    setup do
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      :ok
    end

    test "Configuration is absent from the picker", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-add-step-picker option[value='request_transform']")
      refute has_element?(view, "#pipeline-add-step-picker option[value='configuration']")
    end

    test "a stored Configuration step is shown read-only and kept by a save", %{
      conn: conn,
      tenant: tenant
    } do
      step = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 2000}}
      pipeline = create_pipeline(tenant, %{steps: [step]})
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-step-0[data-plugin='configuration']")
      assert has_element?(view, "#pipeline-step-0-unlicensed")
      refute has_element?(view, "#pipeline-step-0 [data-step-editor='configuration']")
      refute has_element?(view, "#pipeline-step-0-timeout-ms")
      assert has_element?(view, "#pipeline-step-0-remove")

      save(view, pipeline)
      assert stored(pipeline, tenant).steps == [step]
    end

    test "a stored Configuration step can be removed", %{conn: conn, tenant: tenant} do
      step = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 2000}}
      pipeline = create_pipeline(tenant, %{steps: [step]})
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      view |> element("#pipeline-step-0-remove") |> render_click()
      save(view, pipeline)

      assert stored(pipeline, tenant).steps == []
    end
  end
end
