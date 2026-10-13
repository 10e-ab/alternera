# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineBudgetsCascadeTest do
  @moduledoc """
  Time budgets and the pipeline cascade (spec 047, T057: FR-019), in every
  door × evaluation mode × HTTP/1.1 and HTTP/2:

    1. A pipeline's `deadline_ms` stops a step that runs past it: the error
       is `deadline`, and On error, with a budget of its own, answers.
    2. A step's `timeout_ms` stops it: `timeout`.
    3. Priority orders the cascade: the lower number runs first.
    4. `continue` re-matches later pipelines against the transformed
       request.
    5. An upstream failure is handled by the On error of the last pipeline
       that applied.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_budgets_cascade_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :http2])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ReverseSite

  @moduletag :system_test

  # A Lua loop that never ends on its own: only a budget stops it.
  @spin "while true do end"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Budgets")

    H.create_pipeline!(ctx, "deadline", "/bc-deadline", %{
      deadline_ms: 500,
      on_receive: [Map.put(H.script(@spin, %{"target" => %{"in" => "vars", "name" => "x"}}), "id", "spin-deadline")],
      on_error: [H.respond(504, "${error.type}")]
    })

    H.create_pipeline!(ctx, "step timeout", "/bc-timeout", %{
      on_receive: [
        @spin
        |> H.script(%{"target" => %{"in" => "vars", "name" => "x"}})
        |> Map.merge(%{"id" => "spin-timeout", "timeout_ms" => 300})
      ],
      on_error: [H.respond(504, "${error.type}")]
    })

    H.create_pipeline!(ctx, "order a", "/bc-order", %{
      priority: 1,
      continue: true,
      on_receive: [H.set_header("X-Seq", "a")]
    })

    H.create_pipeline!(ctx, "order b", "/bc-order", %{
      priority: 2,
      on_receive: [
        H.script(~s{return req.headers["x-seq"] .. "b"}, %{"target" => %{"in" => "request_headers", "name" => "X-Seq"}})
      ]
    })

    H.create_pipeline!(ctx, "rematch source", "/bc-src", %{
      priority: 1,
      continue: true,
      on_receive: [%{"plugin" => "rewrite", "settings" => %{"rewrites" => [%{"type" => "path", "action" => "rewrite", "value" => "/bc-dst/echo"}]}}]
    })

    H.create_pipeline!(ctx, "rematch target", "/bc-dst", %{
      priority: 2,
      on_receive: [H.set_header("X-Rematched", "yes")]
    })

    dead = dead_upstream(ctx)

    H.create_pipeline!(dead, "last a", "/bc-last", %{
      priority: 1,
      continue: true,
      on_receive: [H.set_header("X-A", "1")],
      on_error: [H.respond(503, "handled by a")]
    })

    H.create_pipeline!(dead, "last b", "/bc-last", %{
      priority: 2,
      on_receive: [H.set_header("X-B", "1")],
      on_error: [H.respond(503, "handled by b")]
    })

    {:ok, Map.put(ctx, :dead, dead)}
  end

  defp dead_upstream(%{door: :forward} = ctx),
    do: %{ctx | upstream: %{ctx.upstream | port: H.unused_port()}}

  defp dead_upstream(%{door: :reverse} = ctx) do
    upstream = %{scheme: "http", host: "127.0.0.1", port: H.unused_port()}

    case ReverseSite.start(ctx, "bc-dead-#{ctx.mode}-#{ctx.protocol}", upstream) do
      {:ok, site} ->
        ExUnit.Callbacks.on_exit(fn -> ReverseSite.stop(site) end)
        %{ctx | site: site, host_pattern: "^" <> Regex.escape(site.host) <> "(:\\d+)?$"}

      {:skip, reason} ->
        raise "the dead-upstream reverse site could not be created: #{reason}"
    end
  end

  test "1. deadline_ms stops a long step; On error answers with its own budget", ctx do
    started = System.monotonic_time(:millisecond)
    response = PipelineMatrix.send!(ctx, path: "/bc-deadline/echo")
    elapsed = System.monotonic_time(:millisecond) - started

    assert response.status == 504, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "deadline"
    assert elapsed < 3_000, "the deadline of 500 ms took #{elapsed} ms"

    H.assert_outcome(H.execution!(ctx, response.test_id), "spin-deadline", "failed", error_type: "deadline")
  end

  test "2. a step's timeout_ms stops it", ctx do
    response = PipelineMatrix.send!(ctx, path: "/bc-timeout/echo")

    assert response.status == 504, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "timeout"
    H.assert_outcome(H.execution!(ctx, response.test_id), "spin-timeout", "failed", error_type: "timeout")
  end

  test "3. priority orders the cascade", ctx do
    response = PipelineMatrix.send!(ctx, path: "/bc-order/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert Jason.decode!(response.body)["headers"]["x-seq"] == ["ab"]
  end

  test "4. continue re-matches against the transformed request", ctx do
    response = PipelineMatrix.send!(ctx, path: "/bc-src/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    echo = Jason.decode!(response.body)
    assert echo["path"] == "/bc-dst/echo"
    assert echo["headers"]["x-rematched"] == ["yes"]
  end

  test "5. an upstream failure goes to the last applied pipeline's On error", ctx do
    response = PipelineMatrix.send!(ctx.dead, path: "/bc-last/x")
    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "handled by b"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
