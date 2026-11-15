defmodule AlterneraProxyWeb.PipelinesLive.EditorStepsTest do
  @moduledoc """
  The step lists of the pipeline editor: steps are added to Before, After
  (around Implementation's pivot) or On error from the installed plugins,
  reordered and removed; each step renders its plugin's editor; a save the
  resource refuses shows its message at the step it names; and a
  licence-gated plugin is absent from the picker when it is not licensed.
  DOM ids follow the step's path (`pipeline-step-before-0`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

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

  # A pipeline given no steps gets Implementation `[Upstream]` (the
  # implicit upstream a pipeline without steps had); Before and After start
  # empty, so a request step added to Before takes index 0.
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
        PipelineFactory.with_steps(if attrs == %{}, do: %{on_receive: []}, else: attrs)
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp request_steps(pipeline), do: Flow.split(pipeline).request
  defp response_steps(pipeline), do: Flow.split(pipeline).response

  defp add_step(view, plugin, list \\ "before") do
    view
    |> element("#pipeline-add-step-#{String.replace(list, "/", "-")}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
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
    |> element("#pipeline-step-before-0-add-request")
    |> render_change(%{"pipeline-step-before-0-add-request" => type})
  end

  defp transformation(view, pipeline, tenant) do
    save(view, pipeline)

    [%{"settings" => %{"rewrites" => [transformation]}}] =
      request_steps(stored(pipeline, tenant))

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

  describe "the sections" do
    test "Before's, After's and On error's pickers each offer Choice and Try", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      for section <- ~w(before implementation after on_error) do
        assert has_element?(view, "#pipeline-section-#{section}")
      end

      for picker <- ~w(before after on_error) do
        assert has_element?(view, "#pipeline-add-step-#{picker}")

        assert has_element?(
                 view,
                 "#pipeline-add-step-#{picker} option[value='container:choice']"
               )

        assert has_element?(view, "#pipeline-add-step-#{picker} option[value='container:try']")
      end

      # Implementation holds its Upstream step, so it has no picker; the
      # other lists are empty.
      refute has_element?(view, "#pipeline-add-step-implementation")
      refute has_element?(view, "#pipeline-list-implementation-empty")

      for list <- ~w(before after on_error) do
        assert has_element?(view, "#pipeline-list-#{list}-empty")
      end

      assert has_element?(view, "#pipeline-section-before h3", "Before")
      assert has_element?(view, "#pipeline-section-implementation h3", "Implementation")
      assert has_element?(view, "#pipeline-section-after h3", "After")
      assert has_element?(view, "#pipeline-section-on_error h3", "On error")
    end

    test "a step added to a section is saved in it", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite", "after")
      add_step(view, "respond", "on_error")
      assert has_element?(view, "#pipeline-step-after-0[data-plugin='rewrite']")
      assert has_element?(view, "#pipeline-step-on_error-0[data-plugin='respond']")

      save(view, pipeline)
      stored = stored(pipeline, tenant)

      assert request_steps(stored) == []

      assert [%{"id" => "rewrite-1", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}] =
               response_steps(stored)

      assert [%{"id" => "respond-1", "plugin" => "respond"}] = stored.on_error
    end
  end

  describe "the Add step picker" do
    test "offers every installed plugin", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-add-step-before option[value='rewrite']")
      assert has_element?(view, "#pipeline-add-step-before option[value='transform']")
      assert has_element?(view, "#pipeline-add-step-before option[value='configuration']")
      refute has_element?(view, "#pipeline-add-step-before option[value='request_transform']")

      refute has_element?(
               view,
               "#pipeline-add-step-before option[value='response_transform']"
             )
    end

    test "adding Rewrite mounts the transform editor on the request, head types only", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")
      add_step(view, "rewrite")

      assert has_element?(view, "#pipeline-step-before-0[data-plugin='rewrite']")
      assert has_element?(view, "#pipeline-step-before-0 [data-step-editor='rewrite']")
      assert has_element?(view, "#pipeline-step-before-0-add-request")
      refute has_element?(view, "#pipeline-step-before-0-add-response")

      for type <- ~w(protocol host headers path query) do
        assert has_element?(
                 view,
                 "#pipeline-step-before-0-add-request option[value='#{type}']"
               )
      end

      refute has_element?(view, "#pipeline-step-before-0-add-request option[value='body']")
    end

    test "a Rewrite step below the pivot offers headers only", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite", "after")

      assert has_element?(view, "#pipeline-step-after-0-add-response")
      refute has_element?(view, "#pipeline-step-after-0-add-request")
      assert has_element?(view, "#pipeline-step-after-0-add-response option[value='headers']")
      refute has_element?(view, "#pipeline-step-after-0-add-response option[value='body']")
      refute has_element?(view, "#pipeline-step-after-0-add-response option[value='path']")
      refute has_element?(view, "#pipeline-step-after-0-add-response option[value='host']")
    end

    test "adding Transform mounts the transform editor listing the body actions", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "transform")

      assert has_element?(view, "#pipeline-step-before-0 [data-step-editor='transform']")
      assert has_element?(view, "#pipeline-step-before-0-add-request option[value='append']")

      assert has_element?(
               view,
               "#pipeline-step-before-0-add-request option[value='json_remove']"
             )

      refute has_element?(view, "#pipeline-step-before-0-add-request option[value='headers']")

      # Below the pivot, now at index 1.
      add_step(view, "transform", "after")

      assert has_element?(
               view,
               "#pipeline-step-after-0-add-response option[value='json_merge']"
             )
    end

    test "adding Configuration mounts the Configuration editor", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "configuration")

      assert has_element?(view, "#pipeline-step-before-0[data-plugin='configuration']")
      assert has_element?(view, "#pipeline-step-before-0 [data-step-editor='configuration']")
      assert has_element?(view, "#pipeline-step-before-0-retry-policy")
      assert has_element?(view, "#pipeline-step-before-0-timeout-ms")
      assert has_element?(view, "#pipeline-step-before-0-protocol-preference")
    end

    test "Authorize is offered in Before only, mounts its editor and saves with no settings",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-add-step-before option[value='authorize']")
      refute has_element?(view, "#pipeline-add-step-after option[value='authorize']")
      refute has_element?(view, "#pipeline-add-step-on_error option[value='authorize']")

      add_step(view, "authorize")

      assert has_element?(view, "#pipeline-step-before-0[data-plugin='authorize']")
      assert has_element?(view, "#pipeline-step-before-0 [data-step-editor='authorize']")

      assert has_element?(
               view,
               "#pipeline-step-before-0-authorize-profiles[href='/tenants/#{tenant.id}?tenants_tab=authorization']"
             )

      save(view, pipeline)

      assert request_steps(stored(pipeline, tenant)) == [
               %{"id" => "authorize-1", "plugin" => "authorize", "settings" => %{}}
             ]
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
              "plugin" => "rewrite",
              "settings" => %{
                "direction" => "request",
                "rewrites" => [%{"type" => "rewrite", "new_path" => "/v2"}]
              }
            }
          ]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert step_plugins(view) == ["configuration", "rewrite", "upstream"]

      assert has_element?(
               view,
               "#pipeline-step-before-0-retry-policy option[value='safe'][selected]"
             )

      assert has_element?(view, "#pipeline-step-before-1 [data-step-editor='rewrite']")
      assert has_element?(view, "#pipeline-step-before-1-request-0-new_path[value='/v2']")
    end
  end

  describe "ordering and removing" do
    test "move up, move down and remove change the list", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")
      add_step(view, "configuration")
      assert step_plugins(view) == ["rewrite", "configuration", "upstream"]

      # Nodes move within their section: Before's first cannot move up,
      # its last cannot move down.
      assert has_element?(view, "#pipeline-step-before-0-move-up[disabled]")
      refute has_element?(view, "#pipeline-step-before-0-move-down[disabled]")
      assert has_element?(view, "#pipeline-step-before-1-move-down[disabled]")

      view |> element("#pipeline-step-before-1-move-up") |> render_click()
      assert step_plugins(view) == ["configuration", "rewrite", "upstream"]

      view |> element("#pipeline-step-before-0-move-down") |> render_click()
      assert step_plugins(view) == ["rewrite", "configuration", "upstream"]

      view |> element("#pipeline-step-before-0-remove") |> render_click()
      assert step_plugins(view) == ["configuration", "upstream"]
    end

    test "the saved steps follow the list order", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")
      add_step(view, "configuration")

      view
      |> element("#pipeline-step-before-1-retry-policy")
      |> render_change(%{"pipeline-step-before-1-retry-policy" => "safe"})

      view |> element("#pipeline-step-before-1-move-up") |> render_click()
      save(view, pipeline)

      assert request_steps(stored(pipeline, tenant)) == [
               %{
                 "id" => "configuration-1",
                 "plugin" => "configuration",
                 "settings" => %{"retry_policy" => "safe"}
               },
               %{
                 "id" => "rewrite-1",
                 "plugin" => "rewrite",
                 "settings" => %{"rewrites" => []}
               }
             ]
    end

    test "a settings change in a step editor is saved with the step", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")

      view
      |> element("#pipeline-step-before-0-add-request")
      |> render_change(%{"pipeline-step-before-0-add-request" => "path"})

      type_into(view, "pipeline-step-before-0-request-0-new_path", "/v2")

      save(view, pipeline)

      assert request_steps(stored(pipeline, tenant)) == [
               %{
                 "id" => "rewrite-1",
                 "plugin" => "rewrite",
                 "settings" => %{
                   "rewrites" => [%{"type" => "rewrite", "new_path" => "/v2"}]
                 }
               }
             ]
    end

    test "a response Rewrite step saves its own list", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite", "after")

      view
      |> element("#pipeline-step-after-0-add-response")
      |> render_change(%{"pipeline-step-after-0-add-response" => "headers"})

      click(view, "pipeline-step-after-0-response-0-remove-new")
      type_into(view, "pipeline-step-after-0-response-0-remove-0-name", "Server")
      click(view, "pipeline-step-after-0-response-0-remove-new")
      type_into(view, "pipeline-step-after-0-response-0-remove-1-name", "X-Powered-By")

      save(view, pipeline)

      assert response_steps(stored(pipeline, tenant)) == [
               %{
                 "id" => "rewrite-1",
                 "plugin" => "rewrite",
                 "settings" => %{
                   "rewrites" => [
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
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")
      add_transformation(view, "headers")

      click(view, "pipeline-step-before-0-request-0-add-new")
      type_into(view, "pipeline-step-before-0-request-0-add-0-name", "X-Mixed-Case")
      type_into(view, "pipeline-step-before-0-request-0-add-0-value", "1")

      # The inputs keep the text as typed.
      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-add-0-name[value='X-Mixed-Case']"
             )

      assert has_element?(view, "#pipeline-step-before-0-request-0-add-0-value[value='1']")

      assert %{"add" => %{"X-Mixed-Case" => "1"}, "modify" => %{}, "remove" => []} =
               transformation(view, pipeline, tenant)
    end

    test "a row without a name stays on screen but is not stored", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")
      add_transformation(view, "headers")

      click(view, "pipeline-step-before-0-request-0-modify-new")
      type_into(view, "pipeline-step-before-0-request-0-modify-0-value", "draft")
      click(view, "pipeline-step-before-0-request-0-modify-new")
      type_into(view, "pipeline-step-before-0-request-0-modify-1-name", "Accept")
      type_into(view, "pipeline-step-before-0-request-0-modify-1-value", "text/plain")

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-value[value='draft']"
             )

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-1-name[value='Accept']"
             )

      assert %{"modify" => %{"Accept" => "text/plain"}} = transformation(view, pipeline, tenant)
    end

    test "a row's bin removes it from the stored value", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")
      add_transformation(view, "headers")

      click(view, "pipeline-step-before-0-request-0-add-new")
      type_into(view, "pipeline-step-before-0-request-0-add-0-name", "X-A")
      type_into(view, "pipeline-step-before-0-request-0-add-0-value", "1")
      click(view, "pipeline-step-before-0-request-0-add-new")
      type_into(view, "pipeline-step-before-0-request-0-add-1-name", "X-B")
      type_into(view, "pipeline-step-before-0-request-0-add-1-value", "2")

      click(view, "pipeline-step-before-0-request-0-add-0-remove")

      # X-B moved up into the first input row.
      assert has_element?(view, "#pipeline-step-before-0-request-0-add-0-name[value='X-B']")
      refute has_element?(view, "#pipeline-step-before-0-request-0-add-1-name")

      assert %{"add" => %{"X-B" => "2"} = add} = transformation(view, pipeline, tenant)
      refute Map.has_key?(add, "X-A")
    end

    test "two rows with one name: the last is stored and the first says so", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")
      add_transformation(view, "headers")

      click(view, "pipeline-step-before-0-request-0-add-new")
      type_into(view, "pipeline-step-before-0-request-0-add-0-name", "X-A")
      type_into(view, "pipeline-step-before-0-request-0-add-0-value", "1")
      click(view, "pipeline-step-before-0-request-0-add-new")
      type_into(view, "pipeline-step-before-0-request-0-add-1-name", "X-A")
      type_into(view, "pipeline-step-before-0-request-0-add-1-value", "2")

      assert has_element?(view, "#pipeline-step-before-0-request-0-add-0-duplicate")
      refute has_element?(view, "#pipeline-step-before-0-request-0-add-1-duplicate")

      assert %{"add" => %{"X-A" => "2"}} = transformation(view, pipeline, tenant)
    end

    test "query parameter rows store the request side's query transformation", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "rewrite")
      add_transformation(view, "query")

      click(view, "pipeline-step-before-0-request-0-add-new")
      type_into(view, "pipeline-step-before-0-request-0-add-0-name", "format")
      type_into(view, "pipeline-step-before-0-request-0-add-0-value", "json")
      click(view, "pipeline-step-before-0-request-0-remove-new")
      type_into(view, "pipeline-step-before-0-request-0-remove-0-name", "debug")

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
              "plugin" => "rewrite",
              "settings" => %{
                "direction" => "request",
                "rewrites" => [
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

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-step-before-0-request-0-add-0-name[value='X-Env']")

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-add-0-value[value='staging']"
             )

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-remove-0-name[value='Cookie']"
             )

      click(view, "pipeline-step-before-0-request-0-remove-0-remove")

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
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_step(view, "configuration")
      add_step(view, "transform")

      view
      |> element("#pipeline-step-before-1-add-request")
      |> render_change(%{"pipeline-step-before-1-add-request" => "regex_replace"})

      type_into(view, "pipeline-step-before-1-request-0-pattern", "(")

      capture_log(fn -> save(view, pipeline) end)

      assert view |> element("#pipeline-step-before-1-errors") |> render() =~
               "does not compile"

      refute has_element?(view, "#pipeline-step-before-0-errors")
      assert request_steps(stored(pipeline, tenant)) == []
    end
  end

  describe "without the auth_profiles licence feature" do
    setup do
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      :ok
    end

    test "Authorize is absent from the picker", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      Licensing.put_test_override(:features, %{auth_profiles: false})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-add-step-before option[value='rewrite']")
      refute has_element?(view, "#pipeline-add-step-before option[value='authorize']")
    end
  end

  describe "without the Configuration licence feature" do
    setup do
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      :ok
    end

    # The step is in every edition; only its proxy keys are licensed.
    test "Configuration is in the picker", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-add-step-before option[value='rewrite']")
      assert has_element?(view, "#pipeline-add-step-before option[value='configuration']")
    end

    test "a stored Configuration step's proxy keys are read-only and kept by a save", %{
      conn: conn,
      tenant: tenant
    } do
      step = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 2000}}
      pipeline = create_pipeline(tenant, %{steps: [step]})
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-step-before-0[data-plugin='configuration']")
      assert has_element?(view, "#pipeline-step-before-0-unlicensed")
      assert has_element?(view, "#pipeline-step-before-0 [data-step-editor='configuration']")
      assert has_element?(view, "fieldset#pipeline-step-before-0-proxy-settings[disabled]")
      assert has_element?(view, "#pipeline-step-before-0-timeout-ms[value='2000']")
      assert has_element?(view, "#pipeline-step-before-0-remove")

      save(view, pipeline)
      assert request_steps(stored(pipeline, tenant)) == [Map.put(step, "id", "configuration-1")]
    end

    test "a stored Configuration step can be removed", %{conn: conn, tenant: tenant} do
      step = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 2000}}
      pipeline = create_pipeline(tenant, %{steps: [step]})
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view |> element("#pipeline-step-before-0-remove") |> render_click()
      save(view, pipeline)

      assert request_steps(stored(pipeline, tenant)) == []
    end
  end
end
