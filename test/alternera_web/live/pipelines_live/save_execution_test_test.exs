defmodule AlterneraWeb.PipelinesLive.SaveExecutionTestTest do
  @moduledoc """
  **Save as test** on a pipeline execution outside its flow
  (`Live.Hooks.SaveExecutionTestHook`): in the Pipelines page's Executions
  tab's expanded row and on a pipeline's card in the Workbench's Pipeline
  Executions tab. The test is the execution's pipeline's, from its exchange; a
  notification links to it in the flow (`?pipeline_test=`). A member who may
  not write tests is refused and nothing is saved.
  """

  # async: false — the Pipelines page is one LiveView with the pipeline
  # editor, whose editing sessions run under the application's supervisor
  # and registry.
  use AlterneraWeb.ConnCase, async: false

  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.ListFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Testing.PipelineTest

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Save execution #{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        priority: 100,
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        direction: :reverse,
        request_headers: %{"accept" => "application/json"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json", "x-part" => "1"},
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"partNo":"1"}),
        response_body_size: 13
      })

    execution =
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        pipeline_revision: pipeline.revision,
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

    {:ok,
     conn: conn, tenant: tenant, pipeline: pipeline, exchange: exchange, execution: execution}
  end

  # A member of `tenant` in `role` (`create_user/1`'s `current_tenant_id`
  # always makes a tenant admin).
  defp sign_in(conn, tenant, role) do
    user =
      create_user(%{email: "save-execution-#{System.unique_integer([:positive])}@example.com"})

    create_membership(user, tenant, to_string(role))

    user =
      Ash.update!(user, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    log_in_user(conn, user)
  end

  defp tests_of(ctx) do
    {:ok, tests} =
      PipelineTest.list_for_pipeline(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)

    tests
  end

  defp open_row(conn, execution) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions&time_range=60")
    assert_row_rendered(view, execution.id)

    view
    |> element("#pipeline-executions-tab [data-row-id='#{execution.id}'] .main-row-content")
    |> render_click()

    view
  end

  test "an expanded Executions row saves a test of the execution's pipeline", ctx do
    view = ctx.conn |> sign_in(ctx.tenant, :tenant_admin) |> open_row(ctx.execution)

    view |> element("#pipeline-execution-save-test-#{ctx.execution.id}") |> render_click()

    assert [test] = tests_of(ctx)
    assert_push_event(view, "notification", %{type: "success", link: link})
    assert link =~ "/pipelines/#{ctx.pipeline.id}/flow?"
    assert link =~ "pipeline_test=#{test.id}"
    assert link =~ "pipeline_tab=tests"
  end

  test "the Pipeline Executions tab of the Workbench saves a test from a pipeline's card", ctx do
    conn = sign_in(ctx.conn, ctx.tenant, :tenant_admin)
    view = open_workbench(conn, "pipeline-executions:#{ctx.exchange.id}")

    button = "[data-workbench-item] [id$='-save-test']"
    assert has_element?(view, button)
    view |> element(button) |> render_click()

    assert [_test] = tests_of(ctx)
    assert_push_event(view, "notification", %{type: "success"})
  end

  test "a member who may not write tests is refused, and nothing is saved", ctx do
    view = ctx.conn |> sign_in(ctx.tenant, :log_viewer) |> open_row(ctx.execution)

    view |> element("#pipeline-execution-save-test-#{ctx.execution.id}") |> render_click()

    assert tests_of(ctx) == []
    assert_push_event(view, "notification", %{type: "error"})
  end

  defp assert_row_rendered(view, id, tries \\ 50) do
    if render(view) =~ "data-row-id=\"#{id}\"" do
      :ok
    else
      if tries == 0 do
        flunk("row #{id} never appeared")
      else
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)
      end
    end
  end
end
