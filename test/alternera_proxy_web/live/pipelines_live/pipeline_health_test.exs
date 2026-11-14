defmodule AlterneraProxyWeb.PipelinesLive.PipelineHealthTest do
  @moduledoc """
  A pipeline's expanded row on /pipelines (`PipelinesLive.PipelineHealth`
  and the panel around it): what it matches in one line, its action buttons, the last day's counts (or that metrics
  are off), its recent recorded executions with OK or Failed in words, and
  its slowest steps by their recorded own time.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.PipelinesLive.PipelineHealth

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Health pipeline",
        host_pattern: "health.example.test",
        priority: 10,
        steps: [
          %{
            "id" => "slow-rewrite",
            "plugin" => "rewrite",
            "settings" => %{
              "direction" => "request",
              "rewrites" => [%{"type" => "rewrite", "new_path" => "/v2"}]
            }
          }
        ]
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  # An execution `seconds_ago`, written directly so its UUIDv7 id carries the
  # time (as `ActivityLinksTest` does), with its summary's steps.
  defp execution(tenant, pipeline, seconds_ago, attrs) do
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)
    id = UUIDv7.from_datetime(at)

    Repo.insert_all("pipeline_executions", [
      Map.merge(
        %{
          id: Ecto.UUID.dump!(id),
          tenant_id: Ecto.UUID.dump!(tenant.id),
          pipeline_id: Ecto.UUID.dump!(pipeline.id),
          request_id: "req-#{System.unique_integer([:positive])}",
          method: "GET",
          original_url: "https://health.example.test/orders?page=2",
          transformed_url: "https://health.example.test/v2",
          conditions_matched: true,
          summary: %{},
          execution_time_us: 1_500,
          success: true,
          inserted_at: DateTime.to_naive(at)
        },
        attrs
      )
    ])

    id
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    view
  end

  test "the panel says what the pipeline matches and offers its actions", ctx do
    view = open(ctx.conn, ctx.pipeline)

    assert has_element?(
             view,
             "#pipeline-details-matches-#{ctx.pipeline.id}",
             "health.example.test"
           )

    assert has_element?(view, "#pipeline-details-flow-#{ctx.pipeline.id}", "Edit")
    assert has_element?(view, "#pipeline-details-match-tester-#{ctx.pipeline.id}")
    # On/off is the row's switch, not one of the panel's actions.
    refute has_element?(view, "#pipeline-details-toggle-#{ctx.pipeline.id}")
    assert has_element?(view, "#pipeline-details-delete-#{ctx.pipeline.id}")
    # The same actions in a menu, shown instead where the panel is narrow.
    for key <- ~w(flow match-tester delete) do
      assert has_element?(
               view,
               "#pipeline_actions_dropdown_#{ctx.pipeline.id} #pipeline-menu-#{key}-#{ctx.pipeline.id}"
             )
    end

    # The old dump of settings and steps is the editor's to show.
    refute has_element?(view, "#pipeline-#{ctx.pipeline.id}-step-before-0")
  end

  test "no recorded execution in the last day says so", ctx do
    view = open(ctx.conn, ctx.pipeline)

    assert has_element?(view, "#pipeline-health-#{ctx.pipeline.id}-recent-none")
    refute has_element?(view, "#pipeline-health-#{ctx.pipeline.id}-slowest")
  end

  test "recent executions say OK or Failed in words, newest first, with the error", ctx do
    ok = execution(ctx.tenant, ctx.pipeline, 120, %{})

    failed =
      execution(ctx.tenant, ctx.pipeline, 60, %{
        success: false,
        error_message: "upstream timed out"
      })

    # Older than a day: not shown.
    old = execution(ctx.tenant, ctx.pipeline, 90_000, %{})

    view = open(ctx.conn, ctx.pipeline)
    prefix = "#pipeline-health-#{ctx.pipeline.id}-execution-"

    assert has_element?(view, prefix <> ok, "OK")
    assert has_element?(view, prefix <> ok, "GET /orders?page=2")
    assert has_element?(view, prefix <> failed, "Failed")
    assert has_element?(view, prefix <> failed, "upstream timed out")
    refute has_element?(view, prefix <> old)

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        "[id^='pipeline-health-#{ctx.pipeline.id}-execution-']:not([id*='-open-'])"
      )
      |> LazyHTML.attribute("id")

    assert ids == [prefix <> failed, prefix <> ok] |> Enum.map(&String.trim_leading(&1, "#"))
  end

  test "the slowest steps are named and timed from the recorded summaries", ctx do
    # A second apart: ids minted from the same millisecond would collide.
    for {us, ago} <- [{1_000, 30}, {3_000, 31}, {2_000, 32}] do
      execution(ctx.tenant, ctx.pipeline, ago, %{
        summary: %{
          "steps" => [
            %{"id" => "slow-rewrite", "time_us" => us, "response" => %{"time_us" => 500}}
          ]
        }
      })
    end

    view = open(ctx.conn, ctx.pipeline)
    row = "#pipeline-health-#{ctx.pipeline.id}-step-slow-rewrite"

    assert has_element?(view, row, "slow-rewrite · Rewrite")
    # Median of 1.5, 2.5 and 3.5 ms, the slowest 3.5 ms, three runs.
    assert has_element?(view, row, "2.5 ms")
    assert has_element?(view, row, "3.5 ms")
  end

  test "an Async scope's runs are neither recent executions nor timed steps", ctx do
    request = execution(ctx.tenant, ctx.pipeline, 60, %{})

    run =
      execution(ctx.tenant, ctx.pipeline, 30, %{
        original_url: "http://async.alternera/health/audit",
        success: false,
        error_message: "step fails (connection): refused",
        summary: %{
          "async_by" => %{"step_id" => "audit", "exchange_id" => Ecto.UUID.generate()},
          "steps" => [%{"id" => "fails", "time_us" => 9_000}]
        }
      })

    view = open(ctx.conn, ctx.pipeline)
    prefix = "#pipeline-health-#{ctx.pipeline.id}-execution-"

    assert has_element?(view, prefix <> request)
    refute has_element?(view, prefix <> run)
    refute has_element?(view, "#pipeline-health-#{ctx.pipeline.id}-step-fails")
  end

  describe "the day's tiles" do
    defp tiles(activity),
      do:
        render_component(&PipelineHealth.day_figures/1,
          id: "health",
          activity:
            Map.merge(
              %{matched: 3, failed: 0, request_p95: 0, response_p95: 0, timeouts: 0},
              activity
            )
        )

    test "say how many Async runs failed, apart from the failed requests" do
      html = tiles(%{async_failed: 2})

      assert html =~ ~s(id="health-async-failed")
      assert html =~ "async runs failed"

      assert tiles(%{async_failed: 1}) =~ "async run failed"
    end

    test "show no Async tile when none failed" do
      refute tiles(%{async_failed: 0}) =~ "health-async-failed"
      refute tiles(%{}) =~ "health-async-failed"
    end
  end

  describe "slowest_steps/2" do
    test "orders by median, reads atom and string keys, drops steps with no time" do
      executions = [
        %{summary: %{steps: [%{id: "a", time_us: 10}, %{id: "b", time_us: 300}]}},
        %{summary: %{"steps" => [%{"id" => "a", "time_us" => 20}, %{"id" => "z"}]}}
      ]

      assert [%{id: "b", median: 300, runs: 1, label: "B"}, %{id: "a", median: 20, max: 20}] =
               PipelineHealth.slowest_steps(executions, %{"b" => "B"})
    end

    test "sums a step's entries in one execution, and every later phase" do
      # A For each's step: one entry per pass, counted as one run.
      executions = [
        %{
          summary: %{
            "steps" => [
              %{"id" => "loop", "time_us" => 10, "request" => %{"time_us" => 1}},
              %{"id" => "loop", "time_us" => 10, "response_body" => %{"time_us" => 4}}
            ]
          }
        }
      ]

      assert [%{id: "loop", median: 25, max: 25, runs: 1}] =
               PipelineHealth.slowest_steps(executions, %{})
    end
  end
end
