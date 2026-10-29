defmodule AlterneraProxyWeb.WorkbenchPipelineEditorOpenersTest do
  @moduledoc """
  Where the pipeline editor opens from with the Workbench on (step 4 of
  `docs/WORKBENCH_DESIGN.md`): the Pipelines page's New and `open_editor`,
  the `/pipelines/:id/edit` and `/pipelines/new` routes (which then show the
  list), and Create pipeline from an exchange (the monitor, Search, the trace
  item). The list's, an exchange's and an execution's Pipeline links, and the
  Pipeline Executions item's View pipeline, open the pipeline's flow
  (`pipeline-flow:`), where it is edited. Each opens a tab; the page behind
  stays. The Workbench is not connected in a page test, so a
  request from the server waits for it as the `workbench:open` event the
  hook holds; a link names its tab in `data-workbench-open`.

  With the feature off the pages behave as before (`pipelines_live/`,
  `create_pipeline_from_exchange_test.exs`, …); two of those are checked
  here too. Last, the Pipelines list follows a save made in the Workbench.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry, and the Pipelines list hears pipeline writes on the
  # tenant's topic.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "WB pipeline openers #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    pipeline = create_pipeline(tenant, "Opened pipeline")

    exchange =
      create_http_exchange(tenant, %{
        url: "https://wbpipeedit.example.test/orders/7",
        response_storage_type: :inline_text,
        response_text_body: ~s({"order": 7}),
        response_body_size: 12,
        response_content_type: "application/json",
        applied_pipeline_ids: [pipeline.id]
      })

    on_exit(fn -> stop_sessions(tenant) end)

    {:ok, conn: log_in_user(conn, ada), tenant: tenant, pipeline: pipeline, exchange: exchange}
  end

  defp create_pipeline(tenant, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "#{name} #{System.unique_integer([:positive])}",
        host_pattern: "opened.example.com",
        priority: 50,
        before: [],
        implementation: [%{"id" => "next", "plugin" => "continue"}],
        after: []
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp record_pipeline_execution(tenant, pipeline, exchange) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{"steps" => []},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(AlterneraProxy.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
  end

  defp params(path),
    do: path |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()

  defp menu_item(exchange, event, prefix \\ ""),
    do: "#actions_dropdown_#{prefix}detail_#{exchange.id} button[phx-click='#{event}']"

  defp mount_workbench(conn, url) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => url, "stored" => nil})
    view
  end

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp await(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  defp open_monitor_row(conn, exchange) do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    view
    |> element("[data-row-id='#{exchange.id}'] .main-row-content")
    |> render_click()

    view
  end

  defp open_search_row(conn, exchange) do
    {:ok, view, _html} = live(conn, "/search?url=wbpipeedit.example.test&time_range=1440")
    render_async(view, 5_000)
    await(fn -> render(view) =~ ~s(data-row-id="#{exchange.id}") end)
    render_click(view, "toggle_expand", %{"id" => exchange.id})
    await(fn -> has_element?(view, "#actions_dropdown_detail_#{exchange.id}") end)
    view
  end

  describe "with the Workbench on" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      :ok
    end

    test "the list's New names the editor's tab, its Pipeline the flow's", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
      await(fn -> render(view) =~ ~s(data-row-id="#{ctx.pipeline.id}") end)

      assert has_element?(view, "#new-pipeline-link[data-workbench-open='pipeline:new']")

      # The row's Pipeline is in its expanded part.
      render_click(view, "toggle_expand", %{"id" => ctx.pipeline.id})

      assert has_element?(
               view,
               "#pipeline-menu-pipeline-#{ctx.pipeline.id}" <>
                 "[data-workbench-open='pipeline-flow:#{ctx.pipeline.id}']"
             )
    end

    test "the tree's Pipeline names the flow's tab; open_editor opens the editor's and the list stays",
         %{conn: conn} = ctx do
      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_group_by=name&pipelines_expanded=0")

      link = "#pipeline-tree-pipeline-#{ctx.pipeline.id}"
      await(fn -> has_element?(view, link) end)
      assert has_element?(view, "#{link}[data-workbench-open='pipeline-flow:#{ctx.pipeline.id}']")

      # The editor's opener, as the server gets it.
      render_click(view, "open_editor", %{"id" => ctx.pipeline.id})

      item = "pipeline:#{ctx.pipeline.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
      refute has_element?(view, "#pipeline-editor-form")
    end

    test "/pipelines/:id/edit opens the tab with its exchange and shows the list with its parameters",
         %{conn: conn} = ctx do
      {:ok, view, _html} =
        live(
          conn,
          "/pipelines/#{ctx.pipeline.id}/edit?exchange=#{ctx.exchange.id}" <>
            "&pipelines_view=table&return_to=%2Fmonitor"
        )

      item = "pipeline:#{ctx.pipeline.id}?exchange=#{ctx.exchange.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})

      path = assert_patch(view)
      assert URI.parse(path).path == "/pipelines"
      assert params(path)["pipelines_view"] == "table"
      refute Map.has_key?(params(path), "return_to")
      refute Map.has_key?(params(path), "exchange")
      refute has_element?(view, "#pipeline-editor-form")
    end

    test "/pipelines/new opens a new pipeline's tab with its seed and shows the list",
         %{conn: conn} = ctx do
      {:ok, view, _html} =
        live(conn, "/pipelines/new?from_exchange=#{ctx.exchange.id}&return_to=%2Fmonitor")

      item = "pipeline:new?from_exchange=#{ctx.exchange.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})

      path = assert_patch(view)
      assert URI.parse(path).path == "/pipelines"
      refute Map.has_key?(params(path), "from_exchange")
      refute Map.has_key?(params(path), "return_to")
      refute has_element?(view, "#pipeline-editor-form")
    end

    test "/pipelines/new is refused, as before, for a member who may not write",
         %{conn: conn} = ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")

      assert {:error, {:live_redirect, %{to: "/pipelines"}}} =
               live(log_in_user(conn, viewer), "/pipelines/new")
    end

    test "Create Pipeline in the monitor's row menu opens a new pipeline's tab",
         %{conn: conn} = ctx do
      view = open_monitor_row(conn, ctx.exchange)
      view |> element(menu_item(ctx.exchange, "create_pipeline")) |> render_click()

      item = "pipeline:new?from_exchange=#{ctx.exchange.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "Create Pipeline in Search's row menu opens a new pipeline's tab", %{conn: conn} = ctx do
      view = open_search_row(conn, ctx.exchange)
      view |> element(menu_item(ctx.exchange, "create_pipeline")) |> render_click()

      item = "pipeline:new?from_exchange=#{ctx.exchange.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "an exchange's Pipeline link names the flow's tab, previewing the exchange",
         %{conn: conn} = ctx do
      view = open_monitor_row(conn, ctx.exchange)

      assert has_element?(
               view,
               "#open-pipeline-#{ctx.pipeline.id}-#{ctx.exchange.id}" <>
                 "[data-workbench-open='pipeline-flow:#{ctx.pipeline.id}?exchange=#{ctx.exchange.id}']"
             )
    end

    test "Create pipeline in a trace tab's member opens a new pipeline's tab after it",
         %{conn: conn} = ctx do
      child =
        create_http_exchange(ctx.tenant, %{
          url: "https://wbpipeedit.example.test/child",
          parent_exchange_id: ctx.exchange.id,
          trace_id: ctx.exchange.id,
          response_storage_type: :inline_text,
          response_text_body: ~s({"child": 1}),
          response_body_size: 11,
          response_content_type: "application/json"
        })

      view = mount_workbench(conn, "http://localhost/monitor")
      render_hook(view, "open", %{"item" => "trace:#{ctx.exchange.id}"})
      view |> element("#trace-modal-toggle-#{child.id}") |> render_click()
      view |> element(menu_item(child, "create_pipeline", "trace-modal-")) |> render_click()

      assert [trace, new] = tab_keys(view)
      assert trace == "trace:#{ctx.exchange.id}"
      assert new =~ ~r/^pipeline:new:/
      assert has_element?(view, "#pipeline-editor-form")
      assert has_element?(view, "#pipeline_host_pattern[value='wbpipeedit.example.test']")
      refute has_element?(view, "#workbench-pill")
    end

    test "the Pipeline Executions tab's View pipeline opens the flow after it, previewing the exchange",
         %{conn: conn} = ctx do
      execution = record_pipeline_execution(ctx.tenant, ctx.pipeline, ctx.exchange)
      executions = "pipeline-executions:#{ctx.exchange.id}"

      view = mount_workbench(conn, "http://localhost/monitor?monitor_tab=http")
      render_hook(view, "open", %{"item" => executions})

      assert has_element?(
               view,
               "#wb-pipeline-execution-card-#{execution.id}-pipeline" <>
                 "[data-workbench-open='pipeline-flow:#{ctx.pipeline.id}?exchange=#{ctx.exchange.id}']"
             )

      view |> element("#workbench-pipeline-executions-edit", "View pipeline") |> render_click()

      flow = "pipeline-flow:#{ctx.pipeline.id}"
      assert tab_keys(view) == [executions, flow]
      canvas = Workbench.item_dom_id(flow) <> "-flow"
      assert has_element?(view, "##{canvas}")
      refute has_element?(view, "#pipeline-editor-form")

      refute has_element?(view, "#workbench-pill")
    end

    test "the Pipelines list follows a save made in the Workbench", %{conn: conn} = ctx do
      {:ok, page, _html} = live(conn, "/pipelines?pipelines_view=table")
      await(fn -> render(page) =~ ctx.pipeline.name end)
      new_name = "Saved in the Workbench #{System.unique_integer([:positive])}"

      workbench = mount_workbench(conn, "http://localhost/pipelines")
      render_hook(workbench, "open", %{"item" => "pipeline:#{ctx.pipeline.id}"})

      workbench
      |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => new_name}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      workbench |> form("#pipeline-editor-form") |> render_submit()

      await(fn -> render(page) =~ new_name end)
    end
  end

  describe "with the Workbench off" do
    test "the tree's Pipeline goes to the flow; open_editor patches to the editor route",
         %{conn: conn} = ctx do
      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_group_by=name&pipelines_expanded=0")

      link = "#pipeline-tree-pipeline-#{ctx.pipeline.id}"
      await(fn -> has_element?(view, link) end)

      assert {:error, {:live_redirect, %{to: to}}} = view |> element(link) |> render_click()
      assert to == "/pipelines/#{ctx.pipeline.id}/flow"

      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_group_by=name&pipelines_expanded=0")

      render_click(view, "open_editor", %{"id" => ctx.pipeline.id})

      assert assert_patch(view) =~ "/pipelines/#{ctx.pipeline.id}/edit"
      assert has_element?(view, "#pipeline-editor-form")
    end

    test "Create Pipeline in the monitor goes to /pipelines/new", %{conn: conn} = ctx do
      view = open_monitor_row(conn, ctx.exchange)

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> element(menu_item(ctx.exchange, "create_pipeline")) |> render_click()

      assert URI.parse(to).path == "/pipelines/new"
      assert params(to)["from_exchange"] == ctx.exchange.id
    end
  end
end
