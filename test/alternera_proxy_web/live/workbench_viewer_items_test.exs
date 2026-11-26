defmodule AlterneraProxyWeb.WorkbenchViewerItemsTest do
  @moduledoc """
  The Workbench's read-only viewers (step 2 of `docs/WORKBENCH_DESIGN.md`)
  in isolation: a test execution (`Workbench.TestExecutionItem`) and an
  exchange's pipeline executions (`Workbench.PipelineExecutionsItem`) as
  tabs, and the trace's member putting its Pipeline Executions Show back.

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    # What does not open is logged at warning level.
    raise_module_level(WorkbenchLive, :info)
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Workbench Viewer User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant}
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    # The page behind, as the hook reports it.
    render_hook(view, "init", %{
      "url" => "http://localhost/monitor?monitor_tab=http",
      "stored" => nil
    })

    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp query(href), do: href |> URI.parse() |> Map.get(:query) |> URI.decode_query()

  defp create_spy(tenant, name, expected) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        type: :spy,
        enabled: true,
        priority: 50,
        status_code: 200,
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
        },
        assertions: %{
          "assertions" => [
            %{
              "id" => "assert-1",
              "type" => "response_body",
              "operator" => "equals",
              "value" => expected
            }
          ],
          "groups" => []
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record_failed_assertion(tenant, test, expected, actual, attrs \\ %{}) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          execution_type: :spy,
          execution_result: :failure,
          match_type: :conditions,
          failure_reason: "Assertions failed",
          assertion_results: %{
            "passed_count" => 0,
            "failed_count" => 1,
            "assertions" => [
              %{
                "assertion_id" => "assert-1",
                "assertion_type" => "response_body",
                "operator" => "equals",
                "passed" => false,
                "expected" => expected,
                "actual" => actual,
                "reason" => "Response body JSON does not match expected JSON"
              }
            ]
          }
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp stored_assertion(test, tenant) do
    Test
    |> Ash.get!(test.id, actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)
    |> Map.fetch!(:assertions)
    |> Map.fetch!("assertions")
    |> hd()
  end

  describe "a test execution" do
    test "opens with the test's name and the execution's details", %{conn: conn} = ctx do
      spy = create_spy(ctx.tenant, "Workbench Spy", "old-value")
      execution = record_failed_assertion(ctx.tenant, spy, "old-value", "new-value")
      key = "test-execution:#{execution.id}"

      view = mount_workbench(conn)
      open(view, key)

      assert tab_keys(view) == [key]
      assert has_element?(view, "#workbench-tab-0-select", "Execution · Workbench Spy")
      item = "#" <> Workbench.item_dom_id(key)
      assert has_element?(view, item, "Assertions failed")
      assert has_element?(view, item, "Response body JSON does not match expected JSON")
      assert has_element?(view, "#p0-wb-execution-assertion-assert-1-update")
      assert has_element?(view, "#workbench-test-execution-edit-test")
    end

    test "one of another tenant, or no execution, opens nothing and is logged",
         %{conn: conn} = ctx do
      other = create_tenant()
      spy = create_spy(other, "Other Spy", "x")
      foreign = record_failed_assertion(other, spy, "x", "y")

      view = mount_workbench(conn)

      log =
        capture_log(fn ->
          open(view, "test-execution:#{foreign.id}")
          open(view, "test-execution:#{Ecto.UUID.generate()}")
          open(view, "test-execution:not-a-uuid")
        end)

      assert log =~
               ~s(Could not open "test-execution:#{foreign.id}": not readable in tenant #{ctx.tenant.id})

      assert log =~ "not a Workbench item"
      refute has_element?(view, "#workbench-modal")
    end

    test "Update assertion to match actual writes the observed value", %{conn: conn} = ctx do
      spy = create_spy(ctx.tenant, "Accept Spy", "old-value")
      execution = record_failed_assertion(ctx.tenant, spy, "old-value", "new-value")

      view = mount_workbench(conn)
      open(view, "test-execution:#{execution.id}")

      html = view |> element("#p0-wb-execution-assertion-assert-1-update") |> render_click()

      assert stored_assertion(spy, ctx.tenant)["value"] == "new-value"
      assert html =~ "passes now"
      refute has_element?(view, "#p0-wb-execution-assertion-assert-1-update")
    end

    test "the accepted assertion stays accepted across a tab switch", %{conn: conn} = ctx do
      spy = create_spy(ctx.tenant, "Switch Spy", "old-value")
      execution = record_failed_assertion(ctx.tenant, spy, "old-value", "new-value")
      other = record_failed_assertion(ctx.tenant, spy, "old-value", "newer-value")

      view = mount_workbench(conn)
      open(view, "test-execution:#{execution.id}")
      view |> element("#p0-wb-execution-assertion-assert-1-update") |> render_click()
      open(view, "test-execution:#{other.id}")
      view |> element("#workbench-tab-0-select") |> render_click()

      assert render(view) =~ "passes now"
      refute has_element?(view, "#p0-wb-execution-assertion-assert-1-update")
    end

    test "Enable JSON normalization changes only the comparison", %{conn: conn} = ctx do
      spy = create_spy(ctx.tenant, "Whitespace Spy", ~s({"a": 1}))
      execution = record_failed_assertion(ctx.tenant, spy, ~s({"a": 1}), ~s({ "a":   1 }))

      view = mount_workbench(conn)
      open(view, "test-execution:#{execution.id}")
      assert render(view) =~ "still fails"

      html = view |> element("#p0-wb-execution-assertion-assert-1-normalize") |> render_click()

      assert html =~ "passes now"
      assertion = stored_assertion(spy, ctx.tenant)
      assert assertion["value"] == ~s({"a": 1})
      assert assertion["normalize_json"] == true
    end

    test "Show in Test opens the run in the test's editor as a tab after it",
         %{conn: conn} = ctx do
      spy = create_spy(ctx.tenant, "Edit Spy", "old-value")
      execution = record_failed_assertion(ctx.tenant, spy, "old-value", "new-value")

      view = mount_workbench(conn)
      open(view, "test-execution:#{execution.id}")
      view |> element("#workbench-test-execution-edit-test") |> render_click()

      assert tab_keys(view) == ["test-execution:#{execution.id}", "test:#{spy.id}"]
      assert has_element?(view, "#workbench-item-test-#{spy.id} #p0-test-editor-form")
      refute has_element?(view, "#workbench-state[data-state=\'minimised\']")

      assert has_element?(
               view,
               "#workbench-item-test-#{spy.id} [id$='test-tab-executions'][aria-checked='true']"
             )

      # The editor's editing session runs under the application's
      # supervisor, not the test's.
      view |> element("#workbench-close") |> render_click()
      key = Sessions.key(ctx.tenant.id, :test, spy.id)

      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end

    test "View Exchange opens the exchange as a tab after it", %{conn: conn} = ctx do
      exchange = create_http_exchange(ctx.tenant, %{url: "https://wbte.example.test/x"})
      spy = create_spy(ctx.tenant, "Exchange Spy", "old-value")

      execution =
        record_failed_assertion(ctx.tenant, spy, "old-value", "new-value", %{
          http_exchange_id: exchange.id
        })

      view = mount_workbench(conn)
      open(view, "test-execution:#{execution.id}")
      view |> element("#workbench-test-execution-view-exchange") |> render_click()

      assert tab_keys(view) == ["test-execution:#{execution.id}", "exchange:#{exchange.id}"]
      refute has_element?(view, "#workbench-state[data-state=\'minimised\']")
    end

    test "a reload restores it", %{conn: conn} = ctx do
      spy = create_spy(ctx.tenant, "Restore Spy", "old-value")
      execution = record_failed_assertion(ctx.tenant, spy, "old-value", "new-value")
      key = "test-execution:#{execution.id}"

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/tests",
        "stored" => %{
          "items" => [%{"key" => key, "tenant_id" => ctx.tenant.id}],
          "selected" => key,
          "minimised" => false
        }
      })

      assert tab_keys(view) == [key]
      assert has_element?(view, "#p0-wb-execution-assertion-assert-1-update")
    end
  end

  describe "pipeline executions" do
    setup ctx do
      pipeline =
        insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "Workbench Exec Pipeline",
          host_pattern: "wbpe.example.test",
          priority: 10
        })

      exchange =
        create_http_exchange(ctx.tenant, %{
          url: "https://wbpe.example.test/new",
          applied_pipeline_ids: [pipeline.id]
        })

      execution = record_pipeline_execution(ctx.tenant, pipeline, exchange)

      %{pipeline: pipeline, exchange: exchange, execution: execution}
    end

    defp record_pipeline_execution(tenant, pipeline, exchange) do
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        method: "GET",
        original_url: "https://wbpe.example.test/old",
        transformed_url: "https://wbpe.example.test/new",
        conditions_matched: true,
        summary: %{
          "steps" => [%{"plugin" => "rewrite", "outcome" => "applied", "summary" => %{}}]
        },
        execution_time_us: 900,
        success: true
      })
      |> Ash.create!(tenant: tenant.id, authorize?: false)
    end

    test "opens with the exchange's id and the modal's body, ids prefixed", %{conn: conn} = ctx do
      key = "pipeline-executions:#{ctx.exchange.id}"
      view = mount_workbench(conn)
      open(view, key)

      assert tab_keys(view) == [key]

      assert has_element?(
               view,
               "#workbench-tab-0-select",
               "Executions · #{String.slice(ctx.exchange.id, 0, 8)}…"
             )

      item = "#" <> Workbench.item_dom_id(key)
      assert has_element?(view, "#{item} #p0-wb-pipeline-executions-modal-content")
      assert has_element?(view, "#p0-wb-pipeline-execution-card-#{ctx.execution.id}")
      refute has_element?(view, "#p0-pipeline-executions-modal-content")
    end

    test "one of another tenant, or one no pipeline ran on, opens nothing and is logged",
         %{conn: conn} = ctx do
      other = create_tenant()
      foreign = create_http_exchange(other, %{url: "https://wbpe.example.test/other"})
      bare = create_http_exchange(ctx.tenant, %{url: "https://wbpe.example.test/bare"})

      view = mount_workbench(conn)

      log =
        capture_log(fn ->
          open(view, "pipeline-executions:#{foreign.id}")
          open(view, "pipeline-executions:#{bare.id}")
        end)

      assert log =~ ~s(Could not open "pipeline-executions:#{foreign.id}")
      assert log =~ ~s(Could not open "pipeline-executions:#{bare.id}": no pipeline ran)
      refute has_element?(view, "#workbench-modal")
    end

    # View pipeline and the card's Pipeline open the pipeline's flow as a
    # tab: `workbench_pipeline_editor_openers_test.exs`.

    test "a card's Pipeline links to the flow, previewing the exchange", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, "pipeline-executions:#{ctx.exchange.id}")

      [href] =
        view
        |> element("#p0-wb-pipeline-execution-card-#{ctx.execution.id}-pipeline")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      assert URI.parse(href).path == "/pipelines/#{ctx.pipeline.id}/flow"

      assert query(href) == %{
               "exchange" => ctx.exchange.id,
               "pipeline_tab" => "executions",
               "tenant_id" => ctx.tenant.id
             }

      assert has_element?(
               view,
               "#p0-wb-pipeline-execution-card-#{ctx.execution.id}-pipeline" <>
                 "[data-workbench-open='pipeline-flow:#{ctx.pipeline.id}?exchange=#{ctx.exchange.id}&pipeline_tab=executions']"
             )
    end

    test "a trace member's Pipeline Executions Show opens them after the trace",
         %{conn: conn} = ctx do
      child =
        create_http_exchange(ctx.tenant, %{
          url: "https://wbpe.example.test/child",
          parent_exchange_id: ctx.exchange.id,
          trace_id: ctx.exchange.id,
          applied_pipeline_ids: [ctx.pipeline.id]
        })

      record_pipeline_execution(ctx.tenant, ctx.pipeline, child)

      view = mount_workbench(conn)
      open(view, "trace:#{ctx.exchange.id}")
      view |> element("#p0-trace-modal-toggle-#{child.id}") |> render_click()

      show = "#p0-trace-modal-show-pipeline-executions-#{child.id}"
      assert has_element?(view, show <> "[data-workbench-open='pipeline-executions:#{child.id}']")

      # The click the hook would catch, as the server gets it without one.
      view |> element(show) |> render_click()

      assert tab_keys(view) == ["trace:#{ctx.exchange.id}", "pipeline-executions:#{child.id}"]
    end
  end
end
