defmodule AlterneraWeb.PipelinesLive.StoredTestRunsTest do
  @moduledoc """
  Spec 067 S4 (T047, T049): stored pipeline test runs on the Pipelines
  page. **Run all tests** stores a run and each pipeline shows its latest
  stored result; a tree node's **Run tests** runs only that label group;
  a node counts the failing tests under it, and a disabled pipeline's
  tests count as neither a pass nor a failure (P5).
  """

  # The runs go through the application's task supervisor as tasks started
  # from the test's LiveView, which carry its `$callers` to the sandbox, and
  # each test's runs are its own tenant's.
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTestRun
  alias Alternera.Testing.PipelineTests

  @timeout 10_000

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    # Grouped by team: "google" is node 0, "parts" node 1.
    a = add_pipeline(tenant, "a.example", %{"team" => "parts"})
    b = add_pipeline(tenant, "b.example", %{"team" => "parts"})
    c = add_pipeline(tenant, "c.example", %{"team" => "google"})
    tests = Map.new([a, b, c], &{&1.id, saved_test(tenant, &1, admin)})

    {:ok,
     conn: log_in_user(conn, admin), tenant: tenant, admin: admin, a: a, b: b, c: c, tests: tests}
  end

  defp set_header(value),
    do: %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => value}}]}
    }

  defp add_pipeline(tenant, host, labels) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "p#{System.unique_integer([:positive])}",
      host_pattern: host,
      labels: labels,
      implementation: [%{"id" => "up", "type" => "upstream"}],
      after: [set_header("1")]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp saved_test(tenant, pipeline, admin) do
    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://#{pipeline.host_pattern}/parts/1",
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json", "x-part" => "1"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"a":1}),
        response_body_size: 7
      })

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)
    test
  end

  defp update_pipeline(pipeline, attrs, tenant) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update!(authorize?: false, tenant: tenant.id)
  end

  defp open_tree(conn) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_group_by=team")
    view
  end

  defp expand(view, path), do: render_click(view, "toggle_labels_node", %{"path" => path})

  defp finished(view) do
    assert_push_event(view, "notification", %{type: "success"}, @timeout)
    render(view)
  end

  defp stored_pipeline_ids(tenant) do
    PipelineTestResult
    |> Ash.read!(tenant: tenant.id, authorize?: false)
    |> Enum.map(& &1.pipeline_id)
    |> Enum.sort()
  end

  test "Run all tests stores a run and each pipeline shows its status", ctx do
    view = open_tree(ctx.conn)
    expand(view, "1")

    assert has_element?(
             view,
             "#pipeline-tree-tests-#{ctx.a.id} [data-tests='not_run']",
             "1 not run"
           )

    view |> element("#pipelines-run-all-tests") |> render_click()
    finished(view)

    assert [%{scope: %{"kind" => "all"}, trigger: :manual, actor_user_id: actor}] =
             Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)

    assert actor == ctx.admin.id
    assert stored_pipeline_ids(ctx.tenant) == Enum.sort([ctx.a.id, ctx.b.id, ctx.c.id])

    assert has_element?(
             view,
             "#pipeline-tree-tests-#{ctx.a.id} [data-tests='passed']",
             "1 passed"
           )

    # The table's rows read the same status.
    {:ok, table, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    assert has_element?(table, "#pipeline-tests-#{ctx.c.id} [data-tests='passed']", "1 passed")
  end

  test "a node's Run tests runs only that label group", ctx do
    view = open_tree(ctx.conn)

    view |> element("#pipelines-tree-node-run-tests-1") |> render_click()
    finished(view)

    assert [%{scope: %{"kind" => "label_group", "labels" => [["team", "parts"]]}}] =
             Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)

    assert stored_pipeline_ids(ctx.tenant) == Enum.sort([ctx.a.id, ctx.b.id])
  end

  test "a host node runs the pipelines of that host pattern", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_group_by=host")

    # Hosts sort a, b, c: node 2 is c.example.
    view |> element("#pipelines-tree-node-run-tests-2") |> render_click()
    finished(view)

    assert stored_pipeline_ids(ctx.tenant) == [ctx.c.id]
  end

  test "a node counts the failing tests under it as runs finish", ctx do
    view = open_tree(ctx.conn)
    refute has_element?(view, "#pipelines-tree-node-tests-1")

    # a's saved answer no longer holds; c is disabled, so its test counts
    # as neither a pass nor a failure.
    update_pipeline(ctx.a, %{after: [set_header("2")]}, ctx.tenant)
    update_pipeline(ctx.c, %{enabled: false, after: [set_header("2")]}, ctx.tenant)

    # A run started elsewhere: the page follows the broadcast.
    {:ok, _run, _results} = PipelineTests.run_scope(:all, ctx.tenant.id)
    render(view)

    assert has_element?(view, "#pipelines-tree-node-tests-1[data-failing='1']", "1 failing")
    refute has_element?(view, "#pipelines-tree-node-tests-0")

    expand(view, "0")
    expand(view, "1")

    assert has_element?(
             view,
             "#pipeline-tree-tests-#{ctx.a.id} [data-tests='failed']",
             "1 failed"
           )

    assert has_element?(
             view,
             "#pipeline-tree-tests-#{ctx.c.id} [data-tests='disabled']",
             "pipeline disabled"
           )
  end
end
