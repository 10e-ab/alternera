defmodule AlterneraProxyWeb.PipelinesLive.EditorRespondFailCallTest do
  @moduledoc """
  The Respond, Fail and Call step editors in the pipeline editor: their
  fields are saved as the plugins read them; Call lists the tenant's other
  pipelines by name and notes a cycle; and the Timeout (ms) field is shown
  on every step, since every plugin's timeout is enforced
  (`Pipelines.StepWatchdog`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Respond Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "respond_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok,
     conn: log_in_user(conn, user), tenant: tenant, pipeline: create_pipeline(tenant, "Main")}
  end

  # Without attributes: Implementation holds only its Upstream step.
  defp create_pipeline(tenant, name, attrs \\ %{on_receive: []}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "#{name} #{System.unique_integer([:positive])}",
            host_pattern: "#{String.downcase(name)}.example.com",
            priority: 50
          },
          attrs
        )
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  # The stored steps of Before.
  defp request_steps(pipeline, tenant),
    do: stored(pipeline, tenant) |> Flow.split() |> Map.fetch!(:request)

  # By default the step goes at Before's end, on the request side.
  defp add_step(view, plugin, list \\ "before") do
    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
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

  @card "pipeline-step-before-0"

  describe "Respond" do
    test "its fields are saved as the plugin reads them", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "respond", "on_error")
      card = "pipeline-step-on_error-0"

      assert has_element?(view, "##{card} [data-step-editor='respond']")

      for {suffix, label} <- [
            {"status", "Status"},
            {"content-type", "Content type"},
            {"body-source", "Body source"},
            {"body", "Body"}
          ] do
        assert has_element?(view, "label[for='#{card}-#{suffix}']", label)
      end

      assert has_element?(view, "##{card}-headers", "Headers")
      # The body's code editor has a find box.
      assert has_element?(view, "textarea##{card}-body[data-find='true']")

      assert has_element?(
               view,
               "##{card}-body-find[phx-hook='EditorFind'][data-target-id='#{card}-body']"
             )

      type_into(view, "#{card}-status", "${error.status}")
      type_into(view, "#{card}-content-type", "application/json")
      type_into(view, "#{card}-body", ~s({"error":"${error.type}"}))

      view |> element("##{card}-header-add") |> render_click()
      type_into(view, "#{card}-header-0-name", "Retry-After")
      type_into(view, "#{card}-header-0-value", "5")

      save(view, pipeline)

      assert [
               %{
                 "id" => "respond-1",
                 "plugin" => "respond",
                 "settings" => %{
                   "status" => "${error.status}",
                   "content_type" => "application/json",
                   "body" => ~s({"error":"${error.type}"}),
                   "headers" => [%{"name" => "Retry-After", "value" => "5"}]
                 }
               }
             ] = stored(pipeline, tenant).on_error
    end

    test "Body from reads a place instead of the Body text", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "respond")

      type_into(view, "#{@card}-body", "dropped")
      type_into(view, "#{@card}-body-source", "from")
      refute has_element?(view, "##{@card}-body")
      type_into(view, "#{@card}-loc-source-in", "request_headers")
      type_into(view, "#{@card}-loc-source-address", "result")
      type_into(view, "#{@card}-status", "201")

      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      assert settings["status"] == 201
      assert settings["body_from"] == %{"in" => "request_headers", "name" => "result"}
      refute Map.has_key?(settings, "body")
    end

    test "From offers the section's places and stores a name as it is read", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "respond")
      kinds = "##{@card}-loc-source-in"

      type_into(view, "#{@card}-body-source", "from")
      refute has_element?(view, "#{kinds} option[value='response_status']")

      # The flow's own test covers a lost side (FlowStepEditorTest): the
      # pipeline editor hands the section's `direction` in on every render.
      type_into(view, "#{@card}-loc-source-in", "request_headers")
      refute has_element?(view, "#{kinds} option[value='response_status']")
      refute has_element?(view, "#{kinds} option[value='response_body']")

      type_into(view, "#{@card}-loc-source-address", " X-Result ")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      assert settings["body_from"] == %{"in" => "request_headers", "name" => "X-Result"}
    end

    test "an error field reads the message when picked, and a cleared name stays cleared", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "respond")

      type_into(view, "#{@card}-body-source", "from")
      type_into(view, "#{@card}-loc-source-in", "error")
      assert has_element?(view, "##{@card}-loc-source-address[value='message']")

      type_into(view, "#{@card}-loc-source-address", "")
      refute has_element?(view, "##{@card}-loc-source-address[value='message']")

      type_into(view, "#{@card}-loc-source-address", "status")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)
      assert settings["body_from"] == %{"in" => "error", "name" => "status"}
    end

    test "a body read from an earlier step's output is shown as that output, not as Text", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, "Lookup", %{
          on_receive: [
            %{
              "id" => "lookup",
              "plugin" => "store",
              "settings" => %{"operation" => "get", "store" => "customers", "key" => "k"}
            },
            %{
              "id" => "respond",
              "plugin" => "respond",
              "settings" => %{
                "status" => 200,
                "body_from" => %{"in" => "steps", "id" => "lookup", "output" => "value"}
              }
            }
          ]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      card = "pipeline-step-before-1"

      assert has_element?(view, "##{card}-body-source option[value='from'][selected]")
      refute has_element?(view, "##{card}-body")

      assert has_element?(
               view,
               "##{card}-loc-source-in option[value='steps:lookup:value'][selected]"
             )
    end
  end

  describe "Fail" do
    test "its fields are saved; a blank field is left out", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "fail")

      assert has_element?(view, "label[for='#{@card}-type']", "Error type")
      assert has_element?(view, "label[for='#{@card}-message']", "Message")
      assert has_element?(view, "label[for='#{@card}-status']", "Status")

      type_into(view, "#{@card}-type", "not_found")
      type_into(view, "#{@card}-message", "no route for ${path}")
      type_into(view, "#{@card}-status", "404")
      type_into(view, "#{@card}-status", "")

      save(view, pipeline)

      assert [
               %{
                 "id" => "fail-1",
                 "plugin" => "fail",
                 "settings" =>
                   %{"type" => "not_found", "message" => "no route for ${path}"} =
                     settings
               }
             ] = request_steps(pipeline, tenant)

      refute Map.has_key?(settings, "status")
      refute Map.has_key?(settings, "error_target")
    end

    test "its error target is saved as typed", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "fail")

      assert has_element?(view, "label[for='#{@card}-error-target']", "Error target")

      type_into(view, "#{@card}-type", "bad_request")
      type_into(view, "#{@card}-error-target", "${path}")

      save(view, pipeline)

      assert [%{"plugin" => "fail", "settings" => %{"error_target" => "${path}"}}] =
               request_steps(pipeline, tenant)
    end
  end

  describe "Call" do
    test "lists the tenant's other pipelines by name and saves the id", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      # A call skips the callee's pivot, so Tax keeps its default Upstream.
      tax = create_pipeline(tenant, "Tax")
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "call")

      select = "##{@card}-pipeline"
      assert has_element?(view, "label[for='#{@card}-pipeline']", "Pipeline")
      assert has_element?(view, "#{select} option[value='#{tax.id}']", tax.name)
      # Not itself.
      refute has_element?(view, "#{select} option[value='#{pipeline.id}']")

      view |> element(select) |> render_change(%{"#{@card}-pipeline" => tax.id})
      refute has_element?(view, "##{@card}-cycle")

      save(view, pipeline)

      assert [%{"plugin" => "call", "settings" => %{"pipeline_id" => id}}] =
               request_steps(pipeline, tenant)

      assert id == tax.id
    end

    test "notes a cycle: the chosen pipeline calls this one back", %{
      conn: conn,
      tenant: tenant
    } do
      # Back calls this pipeline, which keeps its pivot: a call skips the
      # callee's pivot.
      pipeline = create_pipeline(tenant, "Main")

      back =
        create_pipeline(tenant, "Back", %{
          on_receive: [%{"plugin" => "call", "settings" => %{"pipeline_id" => pipeline.id}}]
        })

      other = create_pipeline(tenant, "Other")

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "call")
      select = "##{@card}-pipeline"

      view |> element(select) |> render_change(%{"#{@card}-pipeline" => back.id})
      assert has_element?(view, "##{@card}-cycle", "Calls back into this pipeline")

      view |> element(select) |> render_change(%{"#{@card}-pipeline" => other.id})
      refute has_element?(view, "##{@card}-cycle")
    end

    test "a cycle through another pipeline is noted too", %{
      conn: conn,
      tenant: tenant
    } do
      # This pipeline and Last are called and keep their pivots: a call
      # skips the callee's pivot.
      pipeline = create_pipeline(tenant, "Main")

      last =
        create_pipeline(tenant, "Last", %{
          on_receive: [%{"plugin" => "call", "settings" => %{"pipeline_id" => pipeline.id}}]
        })

      first =
        create_pipeline(tenant, "First", %{
          on_send: [%{"plugin" => "call", "settings" => %{"pipeline_id" => last.id}}]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "call")

      view
      |> element("##{@card}-pipeline")
      |> render_change(%{"#{@card}-pipeline" => first.id})

      assert has_element?(view, "##{@card}-cycle", "Calls back into this pipeline")
    end
  end

  describe "Timeout (ms)" do
    test "is shown on every step: Script, Call, Respond, Fail and Rewrite", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      for plugin <- ~w(script call respond fail rewrite), do: add_step(view, plugin)

      assert has_element?(view, "label[for='pipeline-step-before-0-timeout']", "Timeout (ms)")

      for index <- 0..4 do
        assert has_element?(view, "#pipeline-step-before-#{index}-timeout")
      end

      # Every step has its On failure policy.
      for index <- 0..4 do
        assert has_element?(view, "#pipeline-step-before-#{index}-on-error")
      end
    end
  end
end
