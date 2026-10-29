# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyBudgetHeapTest do
  @moduledoc """
  The two bounds on what a held body may cost (spec 047, T067: B-22,
  B-23), at the forward door in both evaluation modes, over HTTP/1.1 and
  h2c (M-fwd: both bounds are per instance and per step, not per door; the
  h2c rows cover the HTTP/2 codec's hold, which had no budget case):

    * B-22: the held-bytes budget. While a slow step holds a 2 MiB body,
      the budget shows the claim; with the budget cut to 500 KB
      (`ProxyProbe.with_budget!/2`) the same body is not held: with
      `over_limit: bypass` it goes through untouched and the body phase is
      skipped with "held-bytes budget".
    * B-23: the heap guard. A body step runs in a process whose heap is
      limited to max(16 Mi words, 16 words per body byte), shared binaries
      included. A 100 KB body whose regex turns each character into 2 KB
      of text grows past the 128 MiB floor: the step fails with
      `memory_limit`, On error answers, and the next request works. (The
      audit's 30 MB case has a limit near 3.8 GB, which a test cannot
      reach without loading the machine; the floor is the same guard.)

  Every test ends with `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_budget_heap_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c], doors: [:forward])

  alias AlterneraProxy.SystemTest.BodyGen
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe

  @moduletag :system_test

  @mib 1_048_576
  @stall_ms 2_500

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyBudgetHeap")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})
    caller = H.caller!(ctx)

    service =
      "http://localhost:#{ctx.upstreams.plain.port}/service/gen/16/1/binary?stall_after=1&stall_ms=#{@stall_ms}"

    rewrite = fn id, pattern, replacement ->
      Map.put(
        H.transform([
          %{"action" => "regex_replace", "pattern" => pattern, "replacement" => replacement}
        ]),
        "id",
        id
      )
    end

    H.create_pipeline!(ctx, "budget", "/bh-budget/", %{
      body_max_bytes: 4 * @mib,
      over_limit: "bypass",
      on_receive: [
        rewrite.("budget-rewrite", "A", "a"),
        H.request_as(caller, %{
          "method" => "POST",
          "url" => service,
          "source" => %{"in" => "request_body"},
          "target" => %{"in" => "vars", "name" => "svc"},
          "timeout_ms" => 20_000
        })
      ]
    })

    H.create_pipeline!(ctx, "heap", "/bh-heap/", %{
      body_max_bytes: 4 * @mib,
      on_receive: [rewrite.("heap-blowup", ".", String.duplicate("x", 2_048))],
      # memory_limit carries no status of its own.
      on_error: [H.respond(500, "${error.type}")]
    })

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  defp hex(sha), do: Base.encode16(sha, case: :lower)

  defp post(ctx, path, bytes, seed),
    do:
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: path,
        body: {:gen, bytes, seed, :binary},
        read: :full
      )

  defp echo(ctx, response) do
    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)} #{inspect(response.body)}"

    Jason.decode!(response.body)
  end

  test "B-22: the held-bytes budget shows a hold, and a budget too small bypasses it", ctx do
    size = 2 * @mib

    task = Task.async(fn -> post(ctx, "/bh-budget/echo", size, 80) end)
    held = await_claim(task, 30_000)
    held_response = Task.await(task, 60_000)

    assert held != nil, "#{ctx.label}: no claim on the held-bytes budget while the body was held"
    assert held.held_bytes > 0

    rewritten =
      size
      |> BodyGen.stream(80, :binary)
      |> Stream.map(&String.replace(&1, "A", "a"))
      |> BodyGen.sha256_of()

    assert echo(ctx, held_response)["body_sha256"] == hex(rewritten)

    bypassed = ProxyProbe.with_budget!(500_000, fn -> post(ctx, "/bh-budget/echo", size, 81) end)
    assert echo(ctx, bypassed)["body_sha256"] == hex(BodyGen.sha256(size, 81, :binary))

    assert %{"status" => "skipped", "reason" => "held-bytes budget"} =
             get_in(H.execution!(ctx, bypassed.test_id), ["summary", "body", "request"])

    settle(ctx)
  end

  test "B-23: a step past the heap guard fails memory_limit; On error answers; the proxy carries on",
       ctx do
    response = post(ctx, "/bh-heap/echo", 100_000, 82)

    assert response.status == 500,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.body)}"

    assert response.body == "memory_limit"

    step = H.step!(H.execution!(ctx, response.test_id), "heap-blowup")
    assert %{"outcome" => "failed", "error_type" => "memory_limit"} = step["request_body"] || step

    next = post(ctx, "/bh-budget/echo", 1_000, 83)

    assert next.status == 200,
           "#{ctx.label}: the next request: #{inspect(next.status)} #{inspect(next.error)}"

    settle(ctx)
  end

  # The budget while the task's request is in flight: the first reading
  # with a claim, or nil.
  defp await_claim(task, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      Process.sleep(100)
      ProxyProbe.held_bytes()
    end)
    |> Enum.find(fn reading ->
      reading.claims > 0 or Process.info(task.pid) == nil or
        System.monotonic_time(:millisecond) > deadline
    end)
    |> case do
      %{claims: claims} = reading when claims > 0 -> reading
      _ -> nil
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
