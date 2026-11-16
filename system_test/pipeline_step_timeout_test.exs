# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineStepTimeoutTest do
  @moduledoc """
  A step's `timeout_ms` enforced through the live proxy, in every door ×
  evaluation mode × HTTP/1.1, h2c and HTTP/2, in the three sections a step
  runs in: before (the request), the implementation and after (the
  response) (`docs/STEP_TIMEOUT_ENFORCEMENT.md`).

  Two kinds of step run past their time:

    * a Validate step, which runs inline and cannot stop itself: its JSON
      Schema has a `pattern` that backtracks (`^(a+)+$`) checked against
      many strings that almost match, which takes seconds. The watchdog
      kills the process running it at its 300 ms: the request fails closed
      with `timeout` naming the step, answered 502 well before the step
      would have finished, and its error policy (`continue`) does not
      apply;
    * a Script step spinning in a loop, which stops itself at its 300 ms:
      its outcome is recorded as failed with `timeout`, and its error
      policy decides what comes next (`continue` goes on to the upstream;
      the default `fail` answers 502 with `timeout` naming the step).

  Both are counted on the live node's Metrics tab: the per-pipeline
  figures (`PerformanceMetrics.get_pipeline_metrics/2`) list each step
  with how it was stopped, `killed` or `stopped`.

  The tenant's `pipeline_error_detail` is `pipeline` for the file, so an
  answer names the step that failed.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_step_timeout_test.exs
  Requires: the proxy as a named node (`PROXY_NODE`, default
  alternera_proxy@127.0.0.1) with the `metrics` feature licensed, for the
  metric checks.
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe

  @moduletag :system_test

  @timeout_ms 300
  # The stop must come long before the slow step would have finished
  # (`@slow_strings` near-matches take several seconds to check).
  @stopped_within_ms 2_500
  @slow_strings 60
  # Fewer for the response test: the echo upstream refuses a request of more
  # than 50 headers (431), and each near-match still takes about 80 ms.
  @slow_headers_count 36
  @near_match String.duplicate("a", 40) <> "b"

  # The slow schemas are draft 4, which Validate checks with JsonXema and an
  # unbounded `:re` match. A schema without `$schema` is draft 7, which JSV
  # checks under a backtracking budget: the same near-match fails in a few
  # milliseconds there, and no step would run past its timeout.
  @draft_04 "http://json-schema.org/draft-04/schema#"

  # Every string of an array must match: each near-match backtracks to the
  # regex engine's match limit before it fails.
  @slow_array %{
    "$schema" => @draft_04,
    "type" => "array",
    "items" => %{"type" => "string", "pattern" => "^(a+)+$"}
  }

  # The echo upstream's answer lists the request's headers by name: each
  # `x-slow-*` value is checked against the same pattern.
  @slow_headers %{
    "$schema" => @draft_04,
    "type" => "object",
    "properties" => %{
      "headers" => %{
        "type" => "object",
        "patternProperties" => %{
          "^x-slow-" => %{"type" => "array", "items" => %{"type" => "string", "pattern" => "^(a+)+$"}}
        }
      }
    }
  }

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST Step timeout")

    PipelineMatrix.put_tenant_settings!(ctx, %{
      body_transformations_enabled: true,
      pipeline_error_detail: :pipeline
    })

    H.create_pipeline!(ctx, "kill before", "/sto-kill-before", %{
      on_receive: [slow("kill-before", @slow_array)]
    })

    H.create_pipeline!(ctx, "kill implementation", "/sto-kill-impl", %{
      before: [],
      implementation: [slow("kill-impl", @slow_array), H.respond(200, "answered")],
      after: []
    })

    H.create_pipeline!(ctx, "kill after", "/sto-kill-after", %{
      on_send: [slow("kill-after", @slow_headers)]
    })

    H.create_pipeline!(ctx, "spin before", "/sto-spin-before", %{
      on_receive: [spin("spin-before", "continue")]
    })

    H.create_pipeline!(ctx, "spin implementation", "/sto-spin-impl", %{
      before: [],
      implementation: [spin("spin-impl", "continue"), H.respond(200, "answered")],
      after: []
    })

    H.create_pipeline!(ctx, "spin after", "/sto-spin-after", %{
      on_send: [spin("spin-after", "continue")]
    })

    H.create_pipeline!(ctx, "spin fails", "/sto-spin-fail", %{
      on_receive: [spin("spin-fail", "fail")]
    })

    {:ok, Map.put(ctx, :started_at, DateTime.add(DateTime.utc_now(), -60))}
  end

  # A Validate step whose check takes seconds, under a 300 ms timeout and a
  # policy of `continue` that a kill does not apply.
  defp slow(id, schema),
    do:
      Map.merge(H.validate(schema), %{
        "id" => id,
        "timeout_ms" => @timeout_ms,
        "on_error" => "continue"
      })

  # A Lua Script step that never returns, under a 300 ms timeout. Its target
  # is a variable: one on the body (the default) skips a request without one.
  defp spin(id, policy),
    do:
      Map.merge(H.script("while true do end", %{"target" => %{"in" => "vars", "name" => "spun"}}), %{
        "id" => id,
        "timeout_ms" => @timeout_ms,
        "on_error" => policy
      })

  defp slow_body, do: Jason.encode!(List.duplicate(@near_match, @slow_strings))

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  defp post_slow(ctx, path),
    do:
      timed(fn ->
        PipelineMatrix.send!(ctx,
          method: "POST",
          path: path,
          headers: [{"content-type", "application/json"}],
          body: slow_body()
        )
      end)

  # The answer to a pipeline failure: its code and the step it names.
  defp assert_timeout_answer(ctx, response, step_id) do
    assert response.status == 502,
           "#{ctx.label}: #{response.status} #{inspect(response.error)} #{response.body}"

    assert {:ok, %{"error" => error}} = Jason.decode(response.body),
           "#{ctx.label}: not an error answer: #{response.body}"

    assert error["code"] == "timeout", "#{ctx.label}: #{response.body}"
    assert get_in(error, ["innererror", "step", "id"]) == step_id, "#{ctx.label}: #{response.body}"
  end

  # The step's line in the live node's per-pipeline metrics (this node's
  # current minute included), waiting for the recorder to report it.
  defp assert_metric(ctx, step_id, stopped_by) do
    deadline = System.monotonic_time(:millisecond) + 10_000
    await_metric(ctx, step_id, stopped_by, deadline)
  end

  defp await_metric(ctx, step_id, stopped_by, deadline) do
    entries =
      ProxyProbe.call!(AlterneraProxy.Telemetry.PerformanceMetrics, :get_pipeline_metrics, [
        ctx.tenant.id,
        [from: ctx.started_at]
      ])
      |> Enum.flat_map(&Map.get(&1, :step_timeouts, []))

    cond do
      Enum.any?(entries, &(&1.step_id == step_id and &1.stopped_by == stopped_by)) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk(
          "#{ctx.label}: no #{stopped_by} timeout of #{step_id} in the metrics: #{inspect(entries)}"
        )

      true ->
        Process.sleep(200)
        await_metric(ctx, step_id, stopped_by, deadline)
    end
  end

  describe "a step the watchdog kills" do
    test "1. before: the request fails with timeout naming the step, not sent upstream", ctx do
      {response, took_ms} = post_slow(ctx, "/sto-kill-before/echo")

      assert_timeout_answer(ctx, response, "kill-before")
      assert took_ms < @stopped_within_ms, "#{ctx.label}: answered after #{took_ms} ms"
      refute response.headers |> Map.new() |> Map.has_key?("x-pipeline-upstream")
      assert H.recorded!(ctx, response.test_id).status_code == 502
      assert_metric(ctx, "kill-before", "killed")
    end

    test "2. implementation: the request fails with timeout naming the step", ctx do
      {response, took_ms} = post_slow(ctx, "/sto-kill-impl/echo")

      assert_timeout_answer(ctx, response, "kill-impl")
      assert took_ms < @stopped_within_ms, "#{ctx.label}: answered after #{took_ms} ms"
      assert H.recorded!(ctx, response.test_id).status_code == 502
      assert_metric(ctx, "kill-impl", "killed")
    end

    test "3. after: the upstream's response is replaced by the timeout", ctx do
      headers = for n <- 1..@slow_headers_count, do: {"x-slow-#{n}", @near_match}

      {response, took_ms} =
        timed(fn -> PipelineMatrix.send!(ctx, path: "/sto-kill-after/echo", headers: headers) end)

      assert_timeout_answer(ctx, response, "kill-after")
      assert took_ms < @stopped_within_ms, "#{ctx.label}: answered after #{took_ms} ms"
      assert H.recorded!(ctx, response.test_id).status_code == 502
      assert_metric(ctx, "kill-after", "killed")
    end
  end

  describe "a step that stops itself" do
    test "4. before: its policy continues to the upstream, the outcome says timeout", ctx do
      {response, took_ms} = timed(fn -> PipelineMatrix.send!(ctx, path: "/sto-spin-before/echo") end)

      assert response.status == 200,
             "#{ctx.label}: #{response.status} #{inspect(response.error)} #{response.body}"

      assert took_ms < @stopped_within_ms, "#{ctx.label}: answered after #{took_ms} ms"

      H.assert_outcome(H.execution!(ctx, response.test_id), "spin-before", "failed",
        error_type: "timeout"
      )

      assert_metric(ctx, "spin-before", "stopped")
    end

    test "5. implementation: its policy goes on to the next step", ctx do
      response = PipelineMatrix.send!(ctx, path: "/sto-spin-impl/echo")

      assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"
      assert response.body == "answered"

      H.assert_outcome(H.execution!(ctx, response.test_id), "spin-impl", "failed",
        error_type: "timeout"
      )

      assert_metric(ctx, "spin-impl", "stopped")
    end

    test "6. after: the upstream's response goes on", ctx do
      response = PipelineMatrix.send!(ctx, path: "/sto-spin-after/echo")

      assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"
      assert response.body =~ "/sto-spin-after/echo"

      step = H.step!(H.execution!(ctx, response.test_id), "spin-after")
      outcome = step["response"] || step
      assert outcome["error_type"] == "timeout", "#{ctx.label}: #{inspect(step)}"

      assert_metric(ctx, "spin-after", "stopped")
    end

    test "7. under the default policy the request fails with timeout naming the step", ctx do
      response = PipelineMatrix.send!(ctx, path: "/sto-spin-fail/echo")

      assert_timeout_answer(ctx, response, "spin-fail")

      H.assert_outcome(H.execution!(ctx, response.test_id), "spin-fail", "failed",
        error_type: "timeout"
      )
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
