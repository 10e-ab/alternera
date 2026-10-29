defmodule AlterneraProxyWeb.PipelinesLive.FlowTestsTest do
  @moduledoc """
  The flow's Tests mode (`PipelinesLive.FlowTests`, `FlowTestsPanel`):
  Tests lists the pipeline's tests and runs them, against the user's draft
  when there is one; a test picked draws its run on the canvas (the steps'
  outcomes, the test's on the Response end); a draft change while Tests
  is shown runs them again; the run's steps are kept by pipeline
  (`Pipelines.TestRun`'s `pipeline_steps`) and not stored.

  async: false — an editing session runs, registered by its pipeline's key.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTestResult
  alias AlterneraProxy.Testing.PipelineTests

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts.example",
          priority: 100,
          implementation: [%{"id" => "up", "plugin" => "upstream"}],
          after: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
            }
          ]
        }
      )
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
        response_text_body: ~s({"partNo":"100000001D"}),
        response_body_size: 23
      })

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, pipeline: pipeline, saved: test}
  end

  defp open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view |> element("#pipeline-flow-mode-tests") |> render_click()
    render_async(view, 10_000)
    view
  end

  defp outcome(view, test) do
    render_async(view, 10_000)

    view
    |> element("#pipeline-flow-test-#{test.id}-result")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-outcome")
    |> List.first()
  end

  test "Tests lists the tests and runs them", %{conn: conn, pipeline: pipeline, saved: saved} do
    view = open_tests(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-test-#{saved.id}", "GET /parts/1")
    assert outcome(view, saved) == "passed"
    assert has_element?(view, "#pipeline-flow-tests-summary", "the saved pipeline")
  end

  test "a picked test's run is drawn on the canvas", %{
    conn: conn,
    pipeline: pipeline,
    saved: saved
  } do
    view = open_tests(conn, pipeline)
    refute has_element?(view, "#pipeline-flow-test-outcome")

    view |> element("#pipeline-flow-test-#{saved.id} button") |> render_click()

    assert has_element?(view, "#pipeline-flow-test-outcome", "Passed")
    assert has_element?(view, ~s|[data-flow-node="after/0"] .ap-pill|)

    # Picked again, it lets go.
    view |> element("#pipeline-flow-test-#{saved.id} button") |> render_click()
    refute has_element?(view, "#pipeline-flow-test-outcome")
  end

  test "a draft change while Tests is shown runs them again, on the draft",
       %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
    view = open_tests(conn, pipeline)
    assert outcome(view, saved) == "passed"

    view |> element("#pipeline-flow-edit") |> render_click()
    render_hook(view, "select_node", %{"path" => "after/0"})
    view |> element("#pipeline-flow-details-remove") |> render_click()

    # The step details closed: the tests show again, run on the draft.
    assert outcome(view, saved) == "failed"
    assert has_element?(view, "#pipeline-flow-tests-summary", "your draft")
    assert has_element?(view, "#pipeline-flow-mode-tests-failing", "1 failing")

    # Nothing of it is stored, and the pipeline is unchanged.
    assert Ash.read!(PipelineTestResult, tenant: tenant.id, authorize?: false) == []

    assert [%{"id" => "tag"}] =
             Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false).after
  end

  test "a draft the flow does not draw is named, and Edit draws it",
       %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
    # Someone else's change, in the pipeline's draft.
    other = MaskingFixtures.member(tenant, "tenant_admin")
    holder = spawn_link(fn -> Process.sleep(:infinity) end)
    {:ok, session} = Sessions.open(Sessions.key(tenant.id, :pipeline, pipeline.id), seed: %{})
    {:ok, client, _snapshot} = Session.join(session, other, mode: :edit, pid: holder)
    {:ok, _rev} = Session.apply(session, client, %{"type" => "remove_node", "id" => "tag"})

    view = open_tests(conn, pipeline)
    assert has_element?(view, "#pipeline-flow-unseen-draft")
    assert outcome(view, saved) == "passed"

    view |> element("#pipeline-flow-unseen-draft-edit") |> render_click()

    refute has_element?(view, "#pipeline-flow-unseen-draft")
    assert outcome(view, saved) == "failed"
  end

  test "a run's steps are kept by pipeline", %{tenant: tenant, pipeline: pipeline, saved: saved} do
    %{observed: observed} = PipelineTests.run(saved, tenant.id)

    assert %{} =
             steps =
             observed.pipeline_steps[to_string(pipeline.id)]
             |> then(&Map.new(&1, fn step -> {step.path, step} end))

    assert Map.has_key?(steps, "after/0")
  end
end
