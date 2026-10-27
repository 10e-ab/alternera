defmodule ReactiveProxyWeb.PipelinesLive.FlowTest do
  @moduledoc """
  The flow view: the page, `/pipelines/:id/flow`, and the Workbench's flow
  tab (`Workbench.PipelineFlowItem`). The saved pipeline's sections and
  steps as a read-only diagram, a click's step details, a Call step's link
  to the callee's flow, the wrappers drawn around it on request, and a
  redraw when the pipeline is saved.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxyWeb.Workbench
  alias ReactiveProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Flow Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "flow_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    callee = create_pipeline(tenant, %{name: "Audit #{System.unique_integer([:positive])}"})

    pipeline =
      create_pipeline(tenant, %{
        name: "Orders #{System.unique_integer([:positive])}",
        before: [
          %{
            "type" => "choice",
            "id" => "by-method",
            "branches" => [
              %{
                "when" => [%{"type" => "method", "value" => "GET"}],
                "steps" => [%{"id" => "deny", "plugin" => "fail", "settings" => %{}}]
              }
            ],
            "otherwise" => []
          }
        ],
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
        after: [
          %{"id" => "audit", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
        ]
      })

    {:ok,
     conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline, callee: callee}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          host_pattern: "flow-#{tenant.id}.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # A pipeline before `pipeline` in the cascade, on its host, that passes
  # the request on: it wraps every request `pipeline` takes.
  defp create_wrapper(tenant) do
    create_pipeline(tenant, %{
      name: "Context #{System.unique_integer([:positive])}",
      priority: 10,
      before: [%{"id" => "tag", "plugin" => "fail", "settings" => %{}}],
      implementation: [%{"id" => "continue", "plugin" => "continue"}]
    })
  end

  describe "the page" do
    test "draws the sections, the containers' lanes and the pivot", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      assert has_element?(view, "#pipeline-flow-section-before")
      assert has_element?(view, "#pipeline-flow-section-implementation")
      assert has_element?(view, "#pipeline-flow-section-after")
      assert has_element?(view, "#pipeline-flow-section-on_error")
      assert has_element?(view, "[id='pipeline-flow-node-before/0'].rp-flow-container", "Choice")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-before/0'] .rp-flow-lane-label",
               "method GET"
             )

      assert has_element?(view, "[id='pipeline-flow-node-before/0/branch:0/0']", "deny")
      assert has_element?(view, "[id='pipeline-flow-node-implementation/0'].rp-flow-node-pivot")
      assert has_element?(view, "#pipeline-flow-open-editor")
      assert has_element?(view, "#pipeline-flow-no-wrappers")
    end

    test "a click opens the step's details; a Call step links to the callee's flow", %{
      conn: conn,
      pipeline: pipeline,
      callee: callee
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      refute has_element?(view, "#pipeline-flow-details")
      render_hook(view, "select_node", %{"path" => "after/0"})

      assert has_element?(view, "#pipeline-flow-details", "audit")

      assert has_element?(
               view,
               ~s(#pipeline-flow-details a[href="/pipelines/#{callee.id}/flow"][data-workbench-open="pipeline-flow:#{callee.id}"]),
               callee.name
             )

      view |> element("#pipeline-flow-details-close") |> render_click()
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "the wrappers switch draws the pipeline inside its wrapper's Continue", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      wrapper = create_wrapper(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      assert has_element?(view, "#pipeline-flow-wrappers[aria-checked='false']")
      refute has_element?(view, "#pipeline-flow-frame-w0")

      view |> element("#pipeline-flow-wrappers") |> render_click()

      assert has_element?(view, "#pipeline-flow-frame-w0", wrapper.name)
      assert has_element?(view, "#pipeline-flow-frame-w0 .rp-pill", "wraps")
      assert has_element?(view, "[id='pipeline-flow-node-w0:before/0']", "tag")
      # The pipeline itself sits inside the wrapper's frame, after its Continue.
      assert has_element?(
               view,
               "#pipeline-flow-frame-w0 #pipeline-flow-frame-self",
               pipeline.name
             )

      render_hook(view, "select_node", %{"path" => "w0:before/0"})
      assert has_element?(view, "#pipeline-flow-details", "tag")

      view |> element("#pipeline-flow-wrappers") |> render_click()
      refute has_element?(view, "#pipeline-flow-frame-w0")
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "a save of the pipeline redraws it", %{conn: conn, pipeline: pipeline, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      refute has_element?(view, "[id='pipeline-flow-node-on_error/0']")

      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{on_error: [%{"id" => "answer", "plugin" => "fail", "settings" => %{}}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      send(view.pid, {:pipeline_changed, tenant.id, pipeline.id, %{}})
      assert has_element?(view, "[id='pipeline-flow-node-on_error/0']", "answer")
    end

    test "an unknown pipeline goes back to the list", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/pipelines"}}} =
               live(conn, ~p"/pipelines/#{Ash.UUID.generate()}/flow")
    end
  end

  describe "the Workbench tab" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)
      :ok
    end

    defp mount_workbench(conn) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/pipelines",
        "stored" => nil
      })

      view
    end

    test "opens as a tab, and keeps a pick and the wrappers across a switch", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      callee: callee
    } do
      wrapper = create_wrapper(tenant)
      key = "pipeline-flow:#{pipeline.id}"
      canvas = "#" <> Workbench.item_dom_id(key) <> "-flow"

      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => key})

      assert has_element?(view, "#workbench-tab-0-select", "Flow · #{pipeline.name}")
      assert has_element?(view, "[id='#{String.trim_leading(canvas, "#")}-node-before/0']")
      assert has_element?(view, "#workbench-pipeline-flow-edit")

      view |> element(canvas) |> render_hook("select_node", %{"path" => "before/0"})
      view |> element("#{canvas}-wrappers") |> render_click()
      assert has_element?(view, "#{canvas}-details", "Choice")
      assert has_element?(view, "#{canvas}-frame-w0", wrapper.name)

      # Another tab and back: the tab is drawn again from its state.
      render_hook(view, "open", %{"item" => "pipeline-flow:#{callee.id}"})
      assert has_element?(view, "#workbench-tab-1-select", "Flow · #{callee.name}")
      view |> element("#workbench-tab-0-select") |> render_click()

      assert has_element?(view, "#{canvas}-details", "Choice")
      assert has_element?(view, "#{canvas}-frame-w0", wrapper.name)
    end
  end
end
