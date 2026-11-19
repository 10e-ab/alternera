defmodule AlterneraProxy.Mcp.PipelineTestsToolsTest do
  @moduledoc """
  Spec 067 S11 (T097): the pipeline-test MCP tools in `Mcp.PipelinesTools`,
  one per JSON:API route, each saying which route it equals. They answer
  as the routes do: masked by the caller's scope, a run stored as the
  API's, a draft run not stored, writes refused below a test writer.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestRun
  alias AlterneraProxy.Testing.PipelineTests

  @secret "Bearer s3cret-token"

  @tools ~w(list_pipeline_tests get_pipeline_test create_pipeline_test update_pipeline_test
            delete_pipeline_test pipeline_test_history run_pipeline_tests
            run_pipeline_tests_on_draft accept_pipeline_test_result pipeline_test_ignorable
            ignore_pipeline_test_field pipeline_test_updates check_pipeline_test_staleness
            update_pipeline_test_answer ignore_pipeline_test_update_field
            dismiss_pipeline_test_update list_pipeline_test_runs get_pipeline_test_run
            list_pipeline_test_schedules set_pipeline_test_schedule
            update_pipeline_test_schedule delete_pipeline_test_schedule)a

  setup do
    tenant = TestHelpers.create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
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
        request_headers: %{"accept" => "application/json", "authorization" => @secret},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"partNo":"1","stock":3}),
        response_body_size: 24
      })

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)
    %{tenant: tenant, pipeline: pipeline, saved: test}
  end

  defp run(tool, args, ctx, role) do
    actor = TestHelpers.member_with_key(ctx.tenant, role)

    PipelinesTools
    |> Ash.ActionInput.for_action(tool, args, actor: actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  test "every tool names the route it equals, in the action and in what clients are listed" do
    listed = Map.new(AshAi.Info.tools(AlterneraProxy.Mcp), &{&1.name, &1.description})

    for tool <- @tools do
      action = Ash.Resource.Info.action(PipelinesTools, tool)
      assert action, "no action #{tool}"
      assert action.description =~ ~r{The same as (GET|POST|PATCH|DELETE) /tenants/:tenant_id/}
      assert listed[tool] =~ ~r{The same as (GET|POST|PATCH|DELETE) /tenants/:tenant_id/}
    end
  end

  test "lists and reads, masked for a test admin", ctx do
    assert {:ok, %{count: 1}} = run(:list_pipeline_tests, %{}, ctx, :log_viewer)

    assert {:ok, view} = run(:get_pipeline_test, %{id: ctx.saved.id}, ctx, :test_admin)
    assert view["masked"] == true
    refute Jason.encode!(view) =~ "s3cret"
  end

  test "a run is stored as the API's; a draft run is not", ctx do
    assert {:ok, %{results: [%{outcome: :passed}]}} =
             run(:run_pipeline_tests, %{scope: %{"test_id" => ctx.saved.id}}, ctx, :test_admin)

    assert [%{trigger: :api}] =
             Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)

    assert {:ok, %{stored: false, results: [%{outcome: :failed}]}} =
             run(
               :run_pipeline_tests_on_draft,
               %{pipeline_id: ctx.pipeline.id, after: []},
               ctx,
               :test_admin
             )

    assert [_one] = Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)
  end

  # Copies of the saved test (no stubs), oldest first after it.
  defp copies(ctx, n) do
    rows =
      for i <- 1..n,
          do: %{
            pipeline_id: ctx.pipeline.id,
            name: "copy #{i}",
            input: ctx.saved.input,
            expectations: ctx.saved.expectations
          }

    %Ash.BulkResult{status: :success, records: records} =
      Ash.bulk_create(rows, PipelineTest, :create,
        tenant: ctx.tenant.id,
        authorize?: false,
        return_records?: true,
        sorted?: true
      )

    records
  end

  test "a run's results come in the order the tests ran", ctx do
    # One create each: a bulk create may stamp its rows with one inserted_at.
    expected = [ctx.saved.id | for(_ <- 1..3, do: hd(copies(ctx, 1)).id)]

    assert {:ok, %{results: results}} =
             run(:run_pipeline_tests, %{scope: %{"all" => true}}, ctx, :test_admin)

    assert Enum.map(results, & &1.test_id) == expected
  end

  test "a scope above 100 enabled tests is refused and runs nothing", ctx do
    copies(ctx, 100)

    assert {:error, error} =
             run(:run_pipeline_tests, %{scope: %{"all" => true}}, ctx, :test_admin)

    assert Exception.message(error) =~ "101 enabled tests, above the 100"
    assert [] = Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)

    # One pipeline's worth under the cap still runs.
    assert {:ok, %{results: [_one]}} =
             run(:run_pipeline_tests, %{scope: %{"test_id" => ctx.saved.id}}, ctx, :test_admin)
  end

  test "update_pipeline_test sets the staleness comparison and refuses one that is not", ctx do
    assert {:ok, %{"staleness" => %{"compare" => "full", "headers" => %{"upstream" => ["etag"]}}}} =
             run(
               :update_pipeline_test,
               %{
                 id: ctx.saved.id,
                 staleness: %{"compare" => "full", "headers" => %{"upstream" => ["ETag"]}}
               },
               ctx,
               :test_admin
             )

    assert {:error, error} =
             run(
               :update_pipeline_test,
               %{id: ctx.saved.id, staleness: %{"headers" => %{"upstream" => "etag"}}},
               ctx,
               :test_admin
             )

    assert Exception.message(error) =~ "list of header names"
  end

  test "a log viewer may not run or write", ctx do
    assert {:error, %Ash.Error.Forbidden{}} =
             run(:run_pipeline_tests, %{scope: %{"all" => true}}, ctx, :log_viewer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(:delete_pipeline_test, %{id: ctx.saved.id}, ctx, :log_viewer)
  end

  test "a schedule is set without its licence and says it will not run", ctx do
    Licensing.put_test_override(:features, %{scheduled_pipeline_tests: false})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    assert {:ok, %{licensed: false, cron_schedule: "*/15 * * * *"}} =
             run(
               :set_pipeline_test_schedule,
               %{pipeline_id: ctx.pipeline.id, cron_schedule: "*/15 * * * *"},
               ctx,
               :test_admin
             )

    assert {:ok, %{schedules: [_one]}} = run(:list_pipeline_test_schedules, %{}, ctx, :log_viewer)
  end
end
