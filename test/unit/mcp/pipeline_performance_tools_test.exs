defmodule AlterneraProxy.Mcp.PipelinePerformanceToolsTest do
  @moduledoc """
  `explain_exchange_performance`, `get_pipeline_performance` and
  `find_costly_exchanges` (`Mcp.PipelinePerformanceTools`), and the step
  walk under them (`Pipelines.Explore.StepCosts`).
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.AssistantEval
  alias AlterneraProxy.Mcp.PipelinePerformanceTools
  alias AlterneraProxy.Pipelines.Explore.StepCosts
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.TestHelpers

  # A front pipeline: a script, a Call to `back` (two steps of its own), and
  # a Request step whose call went through the proxy as `outbound_id`.
  defp front_summary(outbound_id) do
    %{
      "steps" => [
        %{
          "id" => "parse",
          "plugin" => "script",
          "phase" => "request",
          "outcome" => "skipped",
          "outputs" => %{"outputs" => %{"secret" => "recorded-value"}},
          "request_body" => %{
            "phase" => "request_body",
            "outcome" => "applied",
            "time_us" => 250,
            "reductions" => 7_000
          }
        },
        %{"id" => "rows", "type" => "choice", "outcome" => "branched", "branch" => "otherwise"},
        %{
          "id" => "build",
          "plugin" => "call",
          "phase" => "request",
          "outcome" => "called",
          "time_us" => 0,
          "reductions" => 0,
          "summary" => %{"pipeline_name" => "back"},
          "calls" => [
            %{
              "id" => "head",
              "plugin" => "script",
              "outcome" => "applied",
              "time_us" => 300,
              "reductions" => 11_000
            },
            %{
              "id" => "tail",
              "plugin" => "script",
              "outcome" => "applied",
              "time_us" => 100,
              "reductions" => 2_000
            }
          ]
        },
        %{
          "id" => "fetch",
          "plugin" => "request",
          "phase" => "request",
          "outcome" => "applied",
          "time_us" => 400_000,
          "reductions" => 3_000,
          "summary" => %{
            "outbound_us" => 382_000,
            "calls" => [
              %{
                "url" => "https://api.example/parts/42?token=recorded-value",
                "method" => "GET",
                "status" => 200,
                "attempt" => 1,
                "time_us" => 382_000,
                "exchange_id" => outbound_id
              }
            ]
          }
        }
      ]
    }
  end

  describe "StepCosts" do
    test "a node's memory: its peak and limit, the largest reservation and the waits added up" do
      summary = %{
        "steps" => [
          %{
            "id" => "script",
            "plugin" => "script",
            "outcome" => "applied",
            "time_us" => 10,
            "memory_peak_bytes" => 4_000,
            "memory_limit_bytes" => 16_000,
            "memory_factor" => 6,
            "memory_claim_bytes" => 6_000,
            "memory_claim_wait_ms" => 200,
            "response_body" => %{
              "outcome" => "applied",
              "time_us" => 5,
              "memory_factor" => 22,
              "memory_claim_bytes" => 22_000,
              "memory_claim_wait_ms" => 300,
              "largest_record_bytes" => 900
            }
          },
          %{"id" => "set", "plugin" => "set", "outcome" => "applied", "time_us" => 1}
        ]
      }

      assert [script, set] = StepCosts.tree(summary)

      assert script.memory == %{
               peak_bytes: 4_000,
               limit_bytes: 16_000,
               factor: 22,
               reserved_bytes: 22_000,
               waited_ms: 500,
               largest_record_bytes: 900
             }

      refute Map.has_key?(set, :memory)
    end

    test "a node's own costs, its later phases' included, and a callee's under it" do
      [parse, rows, build, fetch] = StepCosts.tree(front_summary("x"))

      assert %{
               id: "parse",
               outcome: "applied",
               time_us: 250,
               reductions: 7_000,
               phases: ["request_body"]
             } =
               parse

      assert %{type: "choice", time_us: 0, reductions: 0, branch: "otherwise"} = rows

      assert %{
               called: %{pipeline: "back", steps: [_, _]},
               total_reductions: 13_000,
               total_time_us: 400
             } =
               build

      assert %{outbound_us: 382_000, outbound: [%{method: "GET", exchange_id: "x"} = call]} =
               fetch

      refute Map.has_key?(call, :url)

      assert StepCosts.totals([parse, rows, build, fetch]) == {400_650, 23_000}
      assert StepCosts.outbound_exchanges([parse, rows, build, fetch]) == ["x"]

      assert "build › back › head" in Enum.map(StepCosts.flatten([build]), &elem(&1, 0))
    end
  end

  describe "on a tenant" do
    setup do
      tenant = TestHelpers.create_tenant()
      AssistantEval.tenant_conventions!(tenant)
      ctx = %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}

      for {name, host} <- [{"front", "front.example"}, {"api", "api.example"}] do
        AssistantEval.pipeline!(ctx, """
        name: #{name}
        host_pattern: #{host}
        implementation:
          - id: upstream
            type: upstream
        """)
      end

      outbound = exchange(tenant, "https://api.example/parts/42")
      inbound = exchange(tenant, "https://front.example/quote")

      execution!(ctx, "front", inbound.id, front_summary(outbound.id), 23_000, 400_650)

      execution!(
        ctx,
        "api",
        outbound.id,
        %{
          "steps" => [
            %{
              "id" => "map-parts",
              "plugin" => "script",
              "outcome" => "applied",
              "time_us" => 320_000,
              "reductions" => 1_820_000
            }
          ]
        },
        1_820_000,
        320_000
      )

      Map.merge(ctx, %{inbound: inbound, outbound: outbound})
    end

    defp exchange(tenant, url),
      do: AlterneraProxy.ListFixtures.create_http_exchange(tenant, %{url: url})

    defp execution!(ctx, name, exchange_id, summary, reductions, step_time) do
      pipeline = AssistantEval.pipeline(ctx, name)

      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange_id,
        method: "GET",
        original_url: "https://#{name}.example/",
        transformed_url: "https://#{name}.example/",
        conditions_matched: true,
        summary: summary,
        execution_time_us: step_time + 100,
        step_time_us: step_time,
        reductions: reductions,
        success: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
    end

    defp run(ctx, action, args) do
      PipelinePerformanceTools
      |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
      |> Ash.run_action()
    end

    test "an exchange's steps, its callee's and the exchange its Request step made", ctx do
      assert {:ok, result} =
               run(ctx, :explain_exchange_performance, %{exchange_id: ctx.inbound.id})

      assert [%{pipeline: "front", steps: steps, reductions: 23_000}] = result.pipelines
      # The choice cost nothing: left out and counted.
      assert Enum.map(steps, & &1.id) == ["parse", "build", "fetch"]
      assert result.not_shown == 1

      assert [%{exchange_id: outbound, via: "front › fetch", pipelines: [%{pipeline: "api"}]}] =
               result.outbound_exchanges

      assert outbound == ctx.outbound.id

      # The costliest step is the one behind the outbound call.
      assert [%{step: "front › fetch → api › map-parts", reductions: 1_820_000} | rest] =
               result.top_reductions

      assert %{step: "front › build › back › head"} = hd(rest)
      assert [%{step: "front › fetch", time_us: 400_000} | _] = result.top_time

      # No recorded value: neither the call's URL nor a step's outputs.
      refute inspect(result) =~ "recorded-value"
      refute inspect(result) =~ "parts/42"
    end

    test "a step that ran more than once is ranked by its runs added up", ctx do
      iteration = fn reductions ->
        %{
          "id" => "each",
          "calls" => [
            %{
              "id" => "map",
              "plugin" => "script",
              "outcome" => "applied",
              "time_us" => 10,
              "reductions" => reductions
            }
          ]
        }
      end

      looped = exchange(ctx.tenant, "https://front.example/loop")

      execution!(
        ctx,
        "front",
        looped.id,
        %{
          "steps" => [
            %{
              "id" => "big",
              "plugin" => "script",
              "outcome" => "applied",
              "time_us" => 5,
              "reductions" => 5_000
            },
            %{
              "id" => "each",
              "plugin" => "for_each",
              "outcome" => "applied",
              "calls" => [iteration.(2_000), iteration.(2_000), iteration.(2_000)]
            }
          ]
        },
        11_000,
        35
      )

      assert {:ok, result} = run(ctx, :explain_exchange_performance, %{exchange_id: looped.id})

      assert [
               %{step: "front › each › each › map", reductions: 6_000, time_us: 30, runs: 3},
               %{step: "front › big"} | _
             ] =
               result.top_reductions
    end

    test "without following, only the exchange's own pipelines", ctx do
      assert {:ok, result} =
               run(ctx, :explain_exchange_performance, %{
                 exchange_id: ctx.inbound.id,
                 follow_outbound: false
               })

      refute Map.has_key?(result, :outbound_exchanges)
      assert hd(result.top_reductions).step == "front › build › back › head"
    end

    test "an exchange no pipeline ran on is refused", ctx do
      other = exchange(ctx.tenant, "https://elsewhere.example/")

      assert {:error, error} =
               run(ctx, :explain_exchange_performance, %{exchange_id: other.id})

      assert Exception.message(error) =~ "No pipeline execution is recorded"
    end

    test "the costliest executions, by reductions or time", ctx do
      assert {:ok, %{executions: [first, second]}} = run(ctx, :find_costly_exchanges, %{})
      assert %{pipeline: "api", reductions: 1_820_000} = first
      assert second.pipeline == "front"

      assert {:ok, %{executions: [%{pipeline: "front"}, _]}} =
               run(ctx, :find_costly_exchanges, %{by: "time"})

      assert {:ok, %{executions: [%{pipeline: "front"}]}} =
               run(ctx, :find_costly_exchanges, %{pipeline: "front"})
    end

    test "a pipeline's steps ranked from its executions", ctx do
      assert {:ok, result} = run(ctx, :get_pipeline_performance, %{pipeline: "front"})
      assert result.sampled_executions == 1
      assert result.outbound_executions == 1

      # The exchange its Request step made, under that step's path.
      assert [
               %{step: "fetch → api › map-parts", reductions_total: 1_820_000},
               %{step: "build › back › head"} | _
             ] =
               result.steps

      assert Enum.find(result.steps, &(&1.step == "fetch")).outbound_avg_us == 382_000
      refute Enum.any?(result.steps, &(&1.step == "rows"))
    end

    test "without pipeline metrics, the pipelines ranked from their executions", ctx do
      assert {:ok, %{source: "executions", pipelines: [api, front], note: note}} =
               run(ctx, :get_pipeline_performance, %{})

      assert %{pipeline: "api", matched: 1, reductions_total: 1_820_000, failed: 0} = api
      assert %{pipeline: "front", reductions_total: 23_000, step_time_avg_us: 400_650} = front
      assert note =~ "pipeline metrics are off"

      assert {:ok, %{pipelines: [%{pipeline: "front"}, _]}} =
               run(ctx, :get_pipeline_performance, %{sort: "time"})
    end

    test "from the pipeline metrics, an Async scope's failed runs apart from failed", ctx do
      front = AssistantEval.pipeline(ctx, "front")
      at = DateTime.add(DateTime.utc_now(), -60, :second)

      AlterneraProxy.Telemetry.PipelineMetricSnapshot
      |> Ash.Changeset.for_create(:create, %{
        pipeline_id: front.id,
        node: to_string(Node.self()),
        snapshot_at: at,
        interval_seconds: 60,
        matched: 10,
        failed: 1,
        executions_written: 10,
        request_avg: 100.0,
        request_p95: 200.0,
        response_avg: 0.0,
        response_p95: 0.0,
        async_failed: 4
      })
      |> Ash.Changeset.force_change_attribute(
        :id,
        AlterneraProxy.UUIDv7TestHelper.uuid7_from_datetime(at)
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      assert {:ok, %{source: "metrics", pipelines: pipelines}} =
               run(ctx, :get_pipeline_performance, %{})

      assert %{matched: 10, failed: 1, async_failed: 4} =
               Enum.find(pipelines, &(&1.pipeline == "front"))
    end

    test "a sort it does not know is refused", ctx do
      assert {:error, error} = run(ctx, :get_pipeline_performance, %{sort: "size"})
      assert Exception.message(error) =~ "sort must be one of"
    end
  end
end
