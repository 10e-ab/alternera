defmodule AlterneraProxyWeb.WorkbenchViewerOpenersTest do
  @moduledoc """
  Where the Workbench's read-only viewers open from (step 2 of
  `docs/WORKBENCH_DESIGN.md`), with the feature on: an exchange's details
  name the item on their links (`data-workbench-open`, which the hook
  catches), the Tests page's clicks and the `?execution_id=` and
  `?pipeline_executions=` deep links open the item there instead of the
  page's own modal and drop the parameter from the URL. The Workbench is not
  connected in a page test, so each request waits for it as the
  `workbench:open` event the hook holds.

  With the feature off the pages are as they were (`tests_list_tab_test.exs`,
  `pipelines_live/executions_modal_test.exs`, …); the trace modal's member
  still has no Pipeline Executions Show, which the Workbench's trace puts
  back (`workbench_viewer_items_test.exs`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        current_tenant_id: tenant.id,
        timezone: "UTC",
        role: :tenant_admin,
        auto_pause_on_expand: false
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Openers Pipeline",
        host_pattern: "wbopen.example.test",
        priority: 10
      })

    exchange =
      create_http_exchange(tenant, %{
        url: "https://wbopen.example.test/new",
        applied_pipeline_ids: [pipeline.id]
      })

    record_pipeline_execution(tenant, pipeline, exchange)

    test_record = create_mock(tenant)

    execution =
      TestExecution
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test_record.id,
          http_exchange_id: exchange.id,
          execution_type: :mock,
          execution_result: :success,
          match_type: :conditions,
          triggered_by: :manual
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     pipeline: pipeline,
     exchange: exchange,
     test_record: test_record,
     execution: execution}
  end

  defp create_mock(tenant) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Openers Mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: ~s({"ok": true}),
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/test", "operator" => "matches"}
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_pipeline_execution(tenant, pipeline, exchange) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: "https://wbopen.example.test/old",
      transformed_url: "https://wbopen.example.test/new",
      conditions_matched: true,
      summary: %{"steps" => [%{"plugin" => "rewrite", "outcome" => "applied", "summary" => %{}}]},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp params(path),
    do: path |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()

  defp assert_row_rendered(view, id, tries \\ 100) do
    cond do
      render(view) =~ ~s(data-row-id="#{id}") ->
        :ok

      tries > 0 ->
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)

      true ->
        flunk("row #{id} never rendered")
    end
  end

  describe "an exchange's details" do
    test "name the pipeline's flow on Show and the executions on All steps",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/monitor")
      render_async(view, 5_000)
      item = "pipeline-executions:#{ctx.exchange.id}"

      flow =
        "pipeline-flow:#{ctx.pipeline.id}?exchange=#{ctx.exchange.id}&pipeline_tab=executions"

      # The row names nothing: its pipeline is read on the click.
      assert has_element?(view, "#pipelines-badge-#{ctx.exchange.id}")
      refute has_element?(view, "#pipelines-badge-#{ctx.exchange.id}[data-workbench-open]")

      view
      |> element("[data-row-id='#{ctx.exchange.id}'] .main-row-content")
      |> render_click()

      assert has_element?(
               view,
               "#show-pipeline-executions-#{ctx.exchange.id}[data-workbench-open='#{item}']",
               "All steps"
             )

      assert has_element?(
               view,
               ~s(#show-pipeline-flow-#{ctx.exchange.id}[data-workbench-open="#{flow}"]),
               "Show"
             )
    end

    test "name the test execution on its Show link", ctx do
      html =
        render_component(&HttpExchangeComponents.test_execution_details/1,
          test_executed: true,
          test_id: ctx.test_record.id,
          test_execution_id: ctx.execution.id,
          exchange_id: ctx.exchange.id,
          tenant_id: ctx.tenant.id,
          return_to: "/monitor"
        )

      [opens] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#show-test-execution-#{ctx.execution.id}")
        |> LazyHTML.attribute("data-workbench-open")

      assert opens == "test-execution:#{ctx.execution.id}"
    end
  end

  describe "the Tests page with the Workbench on" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      :ok
    end

    test "an execution clicked in the tests list opens there", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view
      |> element(~s([data-row-id="#{ctx.test_record.id}"] div.main-row-content))
      |> render_click()

      view
      |> element(
        ~s([phx-click="toggle_section"][phx-value-test-id="#{ctx.test_record.id}"][phx-value-section="executions"])
      )
      |> render_click()

      view
      |> element(
        ~s([phx-click="show_execution_details"][phx-value-execution-id="#{ctx.execution.id}"])
      )
      |> render_click()

      item = "test-execution:#{ctx.execution.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
      refute render(view) =~ "Execution Details"
    end

    test "a row of the Executions tab opens there instead of expanding", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/tests?tests_tab=executions")
      assert_row_rendered(view, ctx.execution.id)

      view
      |> element(~s([data-row-id="#{ctx.execution.id}"] div.main-row-content))
      |> render_click()

      item = "test-execution:#{ctx.execution.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
      refute render(view) =~ "Test Information"
    end

    test "?execution_id= opens there and leaves the URL", %{conn: conn} = ctx do
      for query <- [
            "execution_id=#{ctx.execution.id}",
            "execution_id=#{ctx.execution.id}&return_to=%2Fmonitor"
          ] do
        {:ok, view, _html} = live(conn, "/tests?" <> query)

        item = "test-execution:#{ctx.execution.id}"
        assert_push_event(view, "workbench:open", %{item: ^item})
        refute Map.has_key?(params(assert_patch(view)), "execution_id")
        refute render(view) =~ "Execution Details"
      end
    end
  end

  describe "?pipeline_executions= with the Workbench on" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      :ok
    end

    for page <- ["/monitor?", "/search?", "/pipelines?pipelines_view=table&"] do
      test "opens there and leaves the URL on #{page}", %{conn: conn} = ctx do
        {:ok, view, _html} = live(conn, unquote(page) <> "pipeline_executions=#{ctx.exchange.id}")

        item = "pipeline-executions:#{ctx.exchange.id}"
        assert_push_event(view, "workbench:open", %{item: ^item})
        refute Map.has_key?(params(assert_patch(view)), "pipeline_executions")
        refute has_element?(view, "#p0-pipeline-executions-modal-content")
      end
    end
  end

  describe "the monitor's trace modal with the Workbench off" do
    test "a member's details keep the Pipeline Executions Show hidden", %{conn: conn} = ctx do
      child =
        create_http_exchange(ctx.tenant, %{
          url: "https://wbopen.example.test/child",
          parent_exchange_id: ctx.exchange.id,
          trace_id: ctx.exchange.id,
          applied_pipeline_ids: [ctx.pipeline.id]
        })

      {:ok, view, _html} = live(conn, ~p"/monitor?trace=#{ctx.exchange.id}")
      view |> element("#trace-modal-toggle-#{child.id}") |> render_click()

      assert has_element?(view, "#trace-modal-detail-#{child.id}")
      assert has_element?(view, "#trace-modal-exchange-applied-pipelines-#{child.id}")
      refute has_element?(view, "#p0-trace-modal-show-pipeline-executions-#{child.id}")
    end
  end
end
