# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineChainingTest do
  @moduledoc """
  One exchange through several pipelines (a `continue` chain), in every
  door × evaluation mode × HTTP/1.1, h2c and HTTP/2. Priority order,
  re-matching on the rewritten request and On error across the chain are
  covered by `pipeline_budgets_cascade_test.exs` and
  `pipeline_on_error_test.exs`; this file covers the rest of the chain:

    1. A pipeline that does not match is skipped and the chain goes on to
       the next; the exchange records the applied pipelines in order and
       each applied pipeline writes its own execution row.
    2. After runs for every applied pipeline, inner to outer: the last
       pipeline's first.
    3. Each pipeline keeps its own variables: two pipelines in the chain
       write a variable of the same name, and each reads its own value, in
       On receive and in On send (where the inner pipeline's runs first).
    4. A Respond in a `continue` pipeline ends the chain: nothing later
       runs and nothing is forwarded.
    5. An answer in an outer pipeline's After replaces the response the
       inner pipelines' After made: what they added is gone.
    6. A pipeline without `continue` ends the chain even when later
       pipelines match.
    7. The exchange's `pipeline_time` sums every pipeline in the chain:
       `request` is the step time of all the applied pipelines' execution
       rows, `response` at least theirs (it may carry the phase's own cost
       too), and `match` the engine's request window less the request-head
       steps.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_chaining_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST Chain")

    # 1. a → (b does not match) → c
    a = H.create_pipeline!(ctx, "skip a", "/ch-skip", %{
      priority: 1,
      continue: true,
      on_receive: [Map.put(H.set_header("X-Chain-A", "1"), "id", "skip-a")]
    })

    b = H.create_pipeline!(ctx, "skip b", "/ch-skip-never", %{
      priority: 2,
      continue: true,
      on_receive: [H.set_header("X-Chain-B", "1")]
    })

    c = H.create_pipeline!(ctx, "skip c", "/ch-skip", %{
      priority: 3,
      on_receive: [Map.put(H.set_header("X-Chain-C", "1"), "id", "skip-c")]
    })

    # 2. After runs inner to outer: b's first, then a's, so a's write to the
    # shared header is the last.
    H.create_pipeline!(ctx, "send a", "/ch-send", %{
      priority: 1,
      continue: true,
      on_send: [H.set_header("X-Send-A", "1"), H.set_header("X-Send-Last", "a")]
    })

    H.create_pipeline!(ctx, "send b", "/ch-send", %{
      priority: 2,
      on_send: [H.set_header("X-Send-B", "1"), H.set_header("X-Send-Last", "b")]
    })

    # 3. a and b each write a variable named origin and read their own.
    H.create_pipeline!(ctx, "vars a", "/ch-vars", %{
      priority: 1,
      continue: true,
      on_receive: [
        H.script(~s{return "from-a"}, %{"target" => %{"in" => "vars", "name" => "origin"}}),
        H.set_header("X-Origin-A", "${var.origin}")
      ],
      on_send: [H.set_header("X-Origin-A-Send", "${var.origin}")]
    })

    H.create_pipeline!(ctx, "vars b", "/ch-vars", %{
      priority: 2,
      on_receive: [
        H.script(~s{return "from-b"}, %{"target" => %{"in" => "vars", "name" => "origin"}}),
        H.set_header("X-Origin-B", "${var.origin}")
      ],
      on_send: [H.set_header("X-Origin-B-Send", "${var.origin}")]
    })

    # 4. a answers in On receive; b never runs.
    H.create_pipeline!(ctx, "answer a", "/ch-answer", %{
      priority: 1,
      continue: true,
      on_receive: [H.respond(418, "answered by a")]
    })

    H.create_pipeline!(ctx, "answer b", "/ch-answer", %{
      priority: 2,
      on_receive: [H.set_header("X-Answer-B", "1")],
      on_send: [H.set_header("X-Answer-B-Send", "1")]
    })

    # 5. b's After runs first, then a's answer replaces its response.
    H.create_pipeline!(ctx, "send answer a", "/ch-send-answer", %{
      priority: 1,
      continue: true,
      on_send: [H.respond(503, "replaced by a")]
    })

    H.create_pipeline!(ctx, "send answer b", "/ch-send-answer", %{
      priority: 2,
      on_receive: [H.set_header("X-Send-Answer-B", "1")],
      on_send: [H.set_header("X-Send-Answer-B-Send", "1")]
    })

    # 6. a continues, b does not, c matches but is never reached.
    H.create_pipeline!(ctx, "stop a", "/ch-stop", %{
      priority: 1,
      continue: true,
      on_receive: [H.set_header("X-Stop-A", "1")]
    })

    H.create_pipeline!(ctx, "stop b", "/ch-stop", %{
      priority: 2,
      on_receive: [H.set_header("X-Stop-B", "1")]
    })

    H.create_pipeline!(ctx, "stop c", "/ch-stop", %{
      priority: 3,
      on_receive: [H.set_header("X-Stop-C", "1")]
    })

    # 7. Two pipelines, each with a slow step in On receive and in On send.
    timed_a =
      H.create_pipeline!(ctx, "timed a", "/ch-timed", %{
        priority: 1,
        continue: true,
        on_receive: [Map.put(spin("a_in"), "id", "timed-a-in")],
        on_send: [Map.put(spin("a_out"), "id", "timed-a-out")]
      })

    timed_b =
      H.create_pipeline!(ctx, "timed b", "/ch-timed", %{
        priority: 2,
        on_receive: [Map.put(spin("b_in"), "id", "timed-b-in")],
        on_send: [Map.put(spin("b_out"), "id", "timed-b-out")]
      })

    {:ok,
     ctx
     |> Map.put(:skip_ids, %{a: a, b: b, c: c})
     |> Map.put(:timed_ids, [timed_a, timed_b])}
  end

  test "1. a pipeline that does not match is skipped; the chain goes on", ctx do
    %{a: a, b: b, c: c} = ctx.skip_ids
    response = PipelineMatrix.send!(ctx, path: "/ch-skip/echo")
    headers = echo!(ctx, response)["headers"]

    assert headers["x-chain-a"] == ["1"]
    assert headers["x-chain-b"] == nil
    assert headers["x-chain-c"] == ["1"]

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.applied_pipeline_ids == [a, c], "applied: #{inspect(exchange.applied_pipeline_ids)}"

    executions = H.executions!(ctx, response.test_id, count: 2)
    assert executions |> Enum.map(& &1["pipeline_id"]) |> Enum.sort() == Enum.sort([a, c])
    refute Enum.any?(executions, &(&1["pipeline_id"] == b))

    a_row = Enum.find(executions, &(&1["pipeline_id"] == a))
    c_row = Enum.find(executions, &(&1["pipeline_id"] == c))
    H.assert_outcome(a_row, "skip-a", "applied")
    H.assert_outcome(c_row, "skip-c", "applied")
  end

  test "2. After runs for every applied pipeline, inner to outer", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ch-send/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert PipelineClient.header(response, "x-send-a") == "1"
    assert PipelineClient.header(response, "x-send-b") == "1"
    assert PipelineClient.header(response, "x-send-last") == "a"
  end

  test "3. each pipeline in the chain keeps its own variables", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ch-vars/echo")
    headers = echo!(ctx, response)["headers"]

    assert headers["x-origin-a"] == ["from-a"]
    assert headers["x-origin-b"] == ["from-b"]
    # b's On send runs before a's: a still reads its own value after b's.
    assert PipelineClient.header(response, "x-origin-b-send") == "from-b"
    assert PipelineClient.header(response, "x-origin-a-send") == "from-a"
  end

  test "4. a Respond in a continue pipeline ends the chain", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ch-answer/echo")

    assert response.status == 418, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "answered by a"
    assert PipelineClient.header(response, "x-pipeline-upstream") == nil
    assert PipelineClient.header(response, "x-answer-b-send") == nil

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.answered_by == "pipeline"
    assert length(exchange.applied_pipeline_ids) == 1
  end

  test "5. an answer in an outer After replaces what the inner After made", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ch-send-answer/echo")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "replaced by a"
    assert PipelineClient.header(response, "x-send-answer-b-send") == nil
  end

  test "6. a pipeline without continue ends the chain", ctx do
    headers = echo!(ctx, PipelineMatrix.send!(ctx, path: "/ch-stop/echo"))["headers"]

    assert headers["x-stop-a"] == ["1"]
    assert headers["x-stop-b"] == ["1"]
    assert headers["x-stop-c"] == nil
  end

  test "7. pipeline_time sums the steps of every pipeline in the chain", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ch-timed/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.applied_pipeline_ids == ctx.timed_ids

    time = pipeline_time!(exchange)
    executions = H.executions!(ctx, response.test_id, count: 2)

    per_pipeline =
      Map.new(ctx.timed_ids, fn id ->
        row = Enum.find(executions, &(&1["pipeline_id"] == id)) || flunk("no row for #{id}")
        {id, phase_times(row)}
      end)

    # Every pipeline spent time on both sides, so a total that left one out
    # cannot match the sum below.
    for {id, phases} <- per_pipeline do
      assert phases["request"] > 0, "#{ctx.label}: no request time for #{id}: #{inspect(phases)}"
      assert phases["response"] > 0, "#{ctx.label}: no response time for #{id}: #{inspect(phases)}"
    end

    sum = fn phases ->
      for {_id, times} <- per_pipeline, phase <- phases, reduce: 0, do: (acc -> acc + times[phase])
    end

    assert time["request"] == sum.(["request", "request_body"]),
           "#{ctx.label}: request #{time["request"]} vs rows #{inspect(per_pipeline)}"

    # The response side may be the door's measured phase cost (the steps
    # plus the phase's own bookkeeping around them) rather than the steps
    # alone, so it is at least every pipeline's steps and close to them:
    # leaving a pipeline out, or counting one twice, is off by a whole
    # step (20 ms and more here).
    response_steps = sum.(["response", "response_body"])

    assert time["response"] >= response_steps,
           "#{ctx.label}: response #{time["response"]} < rows #{inspect(per_pipeline)}"

    assert time["response"] - response_steps < 5_000,
           "#{ctx.label}: response #{time["response"]} far above rows #{inspect(per_pipeline)}"

    window = exchange.pipeline_evaluation_time_us
    assert is_integer(window), "#{ctx.label}: no pipeline_evaluation_time_us"
    assert time["match"] == max(window - sum.(["request"]), 0)
    assert window >= sum.(["request"]), "#{ctx.label}: window #{window} shorter than its steps"
  end

  # A Lua step that loops long enough to take measurable time, keeping its
  # result in a variable so it changes nothing else.
  defp spin(var),
    do:
      H.script(
        "local x = 0 for i = 1, 200000 do x = x + i end return tostring(x)",
        %{"target" => %{"in" => "vars", "name" => var}}
      )

  defp pipeline_time!(exchange) do
    metadata = exchange.metadata || %{}
    time = metadata["pipeline_time"] || metadata[:pipeline_time]
    assert is_map(time), "no pipeline_time in #{inspect(metadata)}"
    Map.new(time, fn {k, v} -> {to_string(k), v} end)
  end

  # An execution row's step time per phase, as `StepOutcomes.step_time/1`
  # sums it: every entry's `time_us` under its `phase`, the later phases'
  # sub-entries and nested calls included.
  defp phase_times(row) do
    zero = Map.new(~w(request request_body response response_body), &{&1, 0})
    row |> get_in(["summary", "steps"]) |> List.wrap() |> Enum.reduce(zero, &entry_time/2)
  end

  defp entry_time(%{} = entry, acc) do
    acc =
      case entry do
        %{"phase" => phase, "time_us" => us} when is_integer(us) and is_map_key(acc, phase) ->
          Map.update!(acc, phase, &(&1 + us))

        _entry ->
          acc
      end

    acc = entry |> Map.get("calls") |> List.wrap() |> Enum.reduce(acc, &entry_time/2)

    Enum.reduce(Map.keys(acc), acc, fn phase, acc ->
      case entry[phase] do
        %{} = later -> entry_time(later, acc)
        _none -> acc
      end
    end)
  end

  defp entry_time(_entry, acc), do: acc

  defp echo!(ctx, response) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    Jason.decode!(response.body)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
