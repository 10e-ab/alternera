defmodule AlterneraWeb.PipelinesLive.FlowResultsTest do
  @moduledoc """
  The results strip under the canvas (`FlowResults`): the preview's
  controls, steps and answer on Configuration, the picked test's run on
  Tests, on the page and in a Workbench tab, and where it is not drawn.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SettingsCache
  alias Alternera.Testing.PipelineTests

  @strip "#pipeline-flow-strip"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      create_pipeline(tenant, %{
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [
          %{
            "id" => "route",
            "type" => "choice",
            "branches" => [
              %{
                "when" => [
                  %{"type" => "method", "value" => "POST"}
                ],
                "steps" => [rewrite("on-post", %{"X-Error" => "1"})]
              }
            ],
            "otherwise" => []
          },
          rewrite("tag", %{"X-Part" => "1"})
        ]
      })

    exchange = exchange(tenant, pipeline)

    {:ok,
     conn: log_in_user(conn, admin),
     tenant: tenant,
     admin: admin,
     pipeline: pipeline,
     exchange: exchange}
  end

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts-#{tenant.id}.example",
          priority: 100
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp exchange(tenant, pipeline) do
    ListFixtures.create_http_exchange(tenant, %{
      url: "http://parts-#{tenant.id}.example/parts/1",
      direction: :reverse,
      status_code: 200,
      upstream: "called",
      applied_pipeline_ids: [pipeline.id],
      response_headers: %{"content-type" => "application/json"},
      original_response: %{"headers" => %{"content-type" => "application/json"}},
      response_storage_type: :inline_text,
      response_text_body: ~s({"partNo":"100000001D"}),
      response_body_size: 23
    })
  end

  defp open(conn, pipeline, query) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?#{query}")
    render_async(view, 10_000)
    view
  end

  describe "Configuration" do
    test "lists the steps that ran and what the client gets",
         %{conn: conn, pipeline: pipeline, exchange: exchange} do
      view = open(conn, pipeline, "exchange=#{exchange.id}")

      assert has_element?(view, "#{@strip} #pipeline-flow-preview-bar", "Linked exchange")
      assert has_element?(view, "#{@strip} #pipeline-flow-inputs-button:not([disabled])")

      # Pressed again, it opens details that lie folded over the canvas.
      assert has_element?(
               view,
               "#pipeline-flow-inputs-button[data-flow-opens-details=pipeline-flow]"
             )

      assert has_element?(view, "#{@strip} #pipeline-flow-strip-status", "200")
      assert has_element?(view, "#pipeline-flow-strip-summary", "1 step changed the exchange")

      assert has_element?(view, "#pipeline-flow-strip-row-implementation-0", "recorded")
      assert has_element?(view, "#pipeline-flow-strip-row-after-1", "applied")
      assert has_element?(view, "#pipeline-flow-strip-row-response", "200")
      refute has_element?(view, "#pipeline-flow-strip-steps", "on-post")
      assert has_element?(view, "#pipeline-flow-strip-idle", "1 step did not run")

      assert has_element?(view, "#pipeline-flow-strip-answer", "200 · application/json")
      assert has_element?(view, "#pipeline-flow-strip-answer", "100000001D")
    end

    test "a row picks its step, as the diagram does",
         %{conn: conn, pipeline: pipeline, exchange: exchange} do
      view = open(conn, pipeline, "exchange=#{exchange.id}")

      view |> element("#pipeline-flow-strip-row-after-1 button") |> render_click()
      assert has_element?(view, "#pipeline-flow[data-flow-selected='after/1']")
      assert has_element?(view, "#pipeline-flow-strip-row-after-1[aria-current='true']")

      view |> element("#pipeline-flow-strip-row-response button") |> render_click()
      assert has_element?(view, "#pipeline-flow-strip-row-response[aria-current='true']")
      refute has_element?(view, "#pipeline-flow-strip-row-after-1[aria-current='true']")
    end

    test "with no exchange says how to get one", %{conn: conn, tenant: tenant} do
      pipeline =
        create_pipeline(tenant, %{
          host_pattern: "unused-#{tenant.id}.example",
          implementation: [%{"id" => "up", "type" => "upstream"}]
        })

      view = open(conn, pipeline, "")
      assert has_element?(view, "#pipeline-flow-strip-none", "No exchange to preview against")
      refute has_element?(view, "#pipeline-flow-strip-toggle")
    end

    test "Parallel and Text have the preview in their own column",
         %{conn: conn, pipeline: pipeline, exchange: exchange} do
      view = open(conn, pipeline, "exchange=#{exchange.id}")

      for layout <- ~w(parallel text) do
        view |> element("#page-bar #pipeline-flow-layout-#{layout}") |> render_click()
        refute has_element?(view, @strip)
      end
    end
  end

  describe "Tests" do
    setup %{pipeline: pipeline, exchange: exchange, admin: admin, tenant: tenant} do
      {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)
      {:ok, saved: test}
    end

    test "a run that passed: how it ended and every step",
         %{conn: conn, pipeline: pipeline, saved: saved} do
      view = open(conn, pipeline, "pipeline_tab=tests")

      assert has_element?(view, @strip, saved.name)
      assert has_element?(view, "#pipeline-flow-strip-outcome[data-outcome='passed']", "Passed")
      assert has_element?(view, "#pipeline-flow-strip-held")
      assert has_element?(view, "#pipeline-flow-strip-row-after-1", "applied")
      assert has_element?(view, "#pipeline-flow-strip-steps", "did not run")

      view |> element("#pipeline-flow-strip-run") |> render_click()
      render_async(view, 10_000)
      assert has_element?(view, "#pipeline-flow-strip-outcome[data-outcome='passed']")
    end

    test "a failure's expectations are in the strip, once",
         %{conn: conn, pipeline: pipeline, saved: saved} do
      pipeline
      |> Ash.Changeset.for_update(:update, %{
        after: [rewrite("tag", %{"X-Part" => "2"})]
      })
      |> Ash.update!(authorize?: false, tenant: pipeline.tenant_id)

      view = open(conn, pipeline, "pipeline_tab=tests")

      assert has_element?(view, "#pipeline-flow-strip-outcome[data-outcome='failed']", "Failed")
      assert has_element?(view, "#{@strip} #pipeline-flow-test-#{saved.id}-failures")

      refute has_element?(
               view,
               "#pipeline-flow-test-panel #pipeline-flow-test-#{saved.id}-failures"
             )

      # In columns there is no diagram and no strip: the test's panel has them.
      render_hook(view, "flow_layout", %{"layout" => "parallel"})
      refute has_element?(view, @strip)

      assert has_element?(
               view,
               "#pipeline-flow-test-panel #pipeline-flow-test-#{saved.id}-failures"
             )
    end
  end

  test "a test being edited keeps its stored failure in its panel, its steps in the strip",
       %{conn: conn, pipeline: pipeline, exchange: exchange, admin: admin, tenant: tenant} do
    {:ok, saved} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

    pipeline
    |> Ash.Changeset.for_update(:update, %{after: [rewrite("tag", %{"X-Part" => "2"})]})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    view = open(conn, pipeline, "pipeline_tab=tests")
    render_hook(view, "flow_test_edit", %{"id" => saved.id})

    refute has_element?(view, "#{@strip} #pipeline-flow-test-#{saved.id}-failures")
    refute has_element?(view, "#pipeline-flow-strip-run")

    assert has_element?(
             view,
             "#pipeline-flow-test-panel #pipeline-flow-test-#{saved.id}-failures"
           )
  end

  test "Executions and History have no strip",
       %{conn: conn, pipeline: pipeline, exchange: exchange} do
    view = open(conn, pipeline, "exchange=#{exchange.id}")

    for tab <- ~w(executions history alerts) do
      render_hook(view, "details_tab", %{"tab" => tab})
      refute has_element?(view, @strip)
    end
  end

  test "a Workbench tab has it too", %{conn: conn, pipeline: pipeline, exchange: exchange} do
    {:ok, view, _html} = live_isolated(conn, AlterneraWeb.WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    key = "pipeline-flow:#{pipeline.id}?exchange=#{exchange.id}"
    render_hook(view, "open", %{"item" => key})
    render_async(view, 10_000)
    flow = "#" <> AlterneraWeb.Workbench.item_dom_id("pipeline-flow:#{pipeline.id}") <> "-flow"

    assert has_element?(view, "#{flow}-strip #{flow}-preview-bar", "Linked exchange")
    view |> element("#{flow}-strip-row-after-1 button") |> render_click()
    assert has_element?(view, "#{flow}-strip-row-after-1[aria-current='true']")
  end
end
