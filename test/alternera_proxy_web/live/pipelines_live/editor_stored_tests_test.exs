defmodule AlterneraProxyWeb.PipelinesLive.EditorStoredTestsTest do
  @moduledoc """
  Spec 067 S4 (T048, T049): the editor's Tests panel shows each test's
  latest STORED result beside the draft's (FR-040), a test's history with
  the version each run used (FR-041), and **Run and save**, which runs
  the saved pipeline and stores the run.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTestRun
  alias AlterneraProxy.Testing.PipelineTests

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        implementation: [%{"id" => "up", "plugin" => "upstream"}],
        after: [set_header("1")]
      })
      |> Ash.create!(actor: admin, tenant: tenant.id)

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json", "x-part" => "1"},
        # What the upstream answered, before the After step set X-Part.
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"a":1}),
        response_body_size: 7
      })

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

    {:ok,
     conn: log_in_user(conn, admin), tenant: tenant, admin: admin, pipeline: pipeline, saved: test}
  end

  defp set_header(value),
    do: %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => value}}]}
    }

  defp open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    view |> element("#pipeline-tests-toggle") |> render_click()
    view
  end

  defp data_outcome(view, selector) do
    [value] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-outcome")

    value
  end

  test "the saved result shows beside the draft's", ctx do
    {:ok, _run, _results} = PipelineTests.run_scope({:pipeline, ctx.pipeline.id}, ctx.tenant.id)

    view = open_tests(ctx.conn, ctx.pipeline)
    id = ctx.saved.id

    assert data_outcome(view, "#pipeline-test-#{id}-saved") == "passed"
    assert data_outcome(view, "#pipeline-test-#{id}-outcome") == "not_run"
    assert has_element?(view, "#pipeline-tests-summary", "Saved: 1 passing · Draft: not run")

    # A draft change, not saved: the After step that sets X-Part is off.
    view |> element("#pipeline-step-after-0-enabled") |> render_click()
    view |> element("#pipeline-tests-run-all") |> render_click()
    render_async(view, 10_000)

    assert data_outcome(view, "#pipeline-test-#{id}-outcome") == "failed"
    assert data_outcome(view, "#pipeline-test-#{id}-saved") == "passed"
    assert has_element?(view, "#pipeline-tests-summary", "Saved: 1 passing · Draft: 1 failing")

    # The draft run stored nothing.
    assert [_one] = Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)
  end

  test "a test's history names the version each run used", ctx do
    {:ok, _run, _results} = PipelineTests.run_scope({:pipeline, ctx.pipeline.id}, ctx.tenant.id)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{after: [set_header("2")]})
    |> Ash.update!(actor: ctx.admin, tenant: ctx.tenant.id)

    {:ok, _run, _results} = PipelineTests.run_scope({:pipeline, ctx.pipeline.id}, ctx.tenant.id)

    assert [%{id: newer, version: later}, %{id: older, version: earlier}] =
             PipelineTests.history(ctx.saved, ctx.tenant.id)

    view = open_tests(ctx.conn, ctx.pipeline)
    id = ctx.saved.id
    assert data_outcome(view, "#pipeline-test-#{id}-saved") == "failed"
    refute has_element?(view, "#pipeline-test-#{id}-history")

    view |> element("#pipeline-test-#{id}-history-toggle") |> render_click()

    assert has_element?(view, "#pipeline-test-#{id}-history-#{newer}", "version #{later}")
    assert has_element?(view, "#pipeline-test-#{id}-history-#{newer} [data-outcome='failed']")
    assert has_element?(view, "#pipeline-test-#{id}-history-#{older}", "version #{earlier}")
    assert has_element?(view, "#pipeline-test-#{id}-history-#{older} [data-outcome='passed']")

    if AlterneraProxy.Licensing.feature_enabled?(:version_history) do
      # Who saved the version, and its changes in the History panel.
      assert has_element?(view, "#pipeline-test-#{id}-history-#{newer}", "by ")

      view |> element("#pipeline-test-#{id}-history-#{newer}-version") |> render_click()
      [%{pipeline_version_id: version_id} | _] = PipelineTests.history(ctx.saved, ctx.tenant.id)
      assert has_element?(view, "#version-#{version_id}-changes")
    end
  end

  test "Run and save runs the saved pipeline and stores the run", ctx do
    view = open_tests(ctx.conn, ctx.pipeline)
    id = ctx.saved.id
    assert data_outcome(view, "#pipeline-test-#{id}-saved") == "not_run"

    view |> element("#pipeline-tests-run-saved") |> render_click()
    render_async(view, 10_000)

    assert data_outcome(view, "#pipeline-test-#{id}-saved") == "passed"

    assert [%{scope: %{"kind" => "pipeline"}, actor_user_id: actor}] =
             Ash.read!(PipelineTestRun, tenant: ctx.tenant.id, authorize?: false)

    assert actor == ctx.admin.id
  end
end
