# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineBodyScriptRecordsTest do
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
      The failure is missing from the execution row and blamed on the
      upstream: D-12, pinned.

  Every test ends with `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_script_records_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ProxyProbe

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

    # Pins D-12 (spec 047): a streamed step that fails after the head is
    # not in the execution row (success, no steps, no error) and the
    # exchange blames the upstream. Flip to the step `failed` with
    # `script_error` and a proxy-side termination when task chip
    # task_107e3d57 lands.
    assert execution["summary"]["steps"] == [],
           "#{ctx.label}: D-12 changed: #{inspect(execution["summary"])}"

    assert execution["success"] == true

    assert exchange.termination == :upstream_aborted,
           "#{ctx.label}: D-12 changed: #{inspect(exchange.termination)}"

    settle(ctx)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
