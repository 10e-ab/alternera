# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyScriptRecordsTest do
  @moduledoc """
  A record script (`function each(r)`, 046 phase 3c) over large JSON
  arrays (spec 047, T069: B-30), in every door × evaluation mode ×
  HTTP/1.1 and h2c (h2c at the forward door only). The script runs once
  per element as the array arrives, so the body is never held:

    * a 200 MB array of about 5 000 records of 40 KB each, and a 100 MB
      array of about a million small records (`:large_body`): every
      element is mapped, in order;
    * a record that raises midway, after mapped elements went out: the
      response is cut off (HTTP/1.1 closes, HTTP/2 resets the stream).
      The step is recorded failed (`script_error`) and the exchange
      blames the pipeline (`proxy_error` / `pipeline_failed`): D-12.

  Every test ends with `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_script_records_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe

  @moduletag :system_test

  @mib 1_048_576
  @fail_at 2_500

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 ScriptRecords")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    H.create_pipeline!(ctx, "each", "/rec-each/", %{
      on_send: [Map.put(H.script("function each(r) return {n = r.id} end"), "id", "each")]
    })

    H.create_pipeline!(ctx, "each fails", "/rec-each-fail/", %{
      on_send: [
        Map.put(
          H.script(
            ~s|function each(r) if r.id == #{@fail_at} then error("record #{@fail_at}") end return {n = r.id} end|
          ),
          "id",
          "each-fail"
        )
      ]
    })

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  defp assert_mapped(ctx, response, at_least) do
    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.error == nil, "#{ctx.label}: #{inspect(response.error)}"
    mapped = Jason.decode!(response.body)
    assert length(mapped) >= at_least, "#{ctx.label}: #{length(mapped)} records"

    assert mapped
           |> Enum.with_index()
           |> Enum.all?(fn {element, i} -> element == %{"n" => i} end),
           "#{ctx.label}: the records are not every element in order"

    assert %{"status" => "streamed"} =
             get_in(H.execution!(ctx, response.test_id), ["summary", "body", "response"])
  end

  @tag :large_body
  test "B-30: each(record) maps a 200 MB array of wide records as it streams", ctx do
    response =
      PipelineMatrix.send!(ctx, path: "/rec-each/gen/200000000/100/json_array_wide", read: :full)

    assert_mapped(ctx, response, 4_900)
    settle(ctx)
  end

  @tag :large_body
  test "B-30: each(record) maps a 100 MB array of about a million records as it streams", ctx do
    response =
      PipelineMatrix.send!(ctx, path: "/rec-each/gen/100000000/101/json_array", read: :full)

    assert_mapped(ctx, response, 900_000)
    settle(ctx)
  end

  test "B-30: a record that fails midway cuts the response off", ctx do
    response =
      PipelineMatrix.send!(ctx,
        path: "/rec-each-fail/gen/#{4 * @mib}/102/json_array",
        read: :hash
      )

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.body_bytes > 0, "#{ctx.label}: nothing was sent before the failing record"
    assert response.error != nil, "#{ctx.label}: a failed record ended in a complete response"

    execution = H.execution!(ctx, response.test_id)
    exchange = H.recorded!(ctx, response.test_id)

    # D-12 (spec 047), fixed: the step that failed after the head is on the
    # execution row as a held step's failure is, and the exchange blames
    # the pipeline, not the upstream.
    step = H.step!(execution, "each-fail")

    assert %{"outcome" => "failed", "error_type" => "script_error"} = step,
           "#{ctx.label}: #{inspect(step)}"

    assert step["error"] =~ "record #{@fail_at}", "#{ctx.label}: #{inspect(step)}"
    assert execution["success"] == false, "#{ctx.label}: #{inspect(execution)}"

    assert %{"type" => "script_error", "step_id" => "each-fail"} = execution["summary"]["error"],
           "#{ctx.label}: #{inspect(execution["summary"])}"

    assert %{"status" => "failed"} = get_in(execution, ["summary", "body", "response"])

    assert {exchange.termination, exchange.termination_reason, exchange.termination_phase} ==
             {:proxy_error, :pipeline_failed, :response_body},
           "#{ctx.label}: #{inspect(Map.take(exchange, [:termination, :termination_reason, :termination_phase]))}"

    settle(ctx)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
