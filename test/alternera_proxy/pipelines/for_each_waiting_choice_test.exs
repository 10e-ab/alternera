defmodule AlterneraProxy.Pipelines.ForEachWaitingChoiceTest do
  @moduledoc """
  A Call counts as a body step (`Runner.Prepare`), so a Choice after one
  waits for the body. A For each iteration and an Async step's run in place
  run their callee in one phase, so such a Choice is decided in that phase,
  as a handler's is, and the steps in it run (finding F39 of the
  alternera-store demo: an SQS delete there never ran, with no error).

  A cache container whose key reads the body waits the same way; in an
  iteration of a head phase it is decided with no body, so it is bypassed
  and its steps run.

  The callees come from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own. The database is only read for the store's
  limits (none set).
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Runner

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = Ecto.UUID.generate()
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp stored(tenant, id, sections) do
    Map.merge(
      %{
        id: id,
        name: id,
        tenant_id: tenant,
        enabled: true,
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      sections
    )
  end

  defp caller(tenant, sections) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "caller"}))
  end

  defp list(value),
    do: %{
      "id" => "set-list",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return json.decode('#{value}')",
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "list"}}]
      }
    }

  defp call(pipeline_id),
    do: %{"id" => "post", "plugin" => "call", "settings" => %{"pipeline_id" => pipeline_id}}

  defp returns(value),
    do: %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => value}}

  # A Set that writes `value` (a template) to the variable `seen`: it reads
  # no body and writes only a variable, so it is phase-neutral, as an SQS
  # delete is.
  defp note(value),
    do: %{
      "id" => "note",
      "plugin" => "set",
      "settings" => %{
        "values" => [%{"to" => %{"in" => "vars", "name" => "seen"}, "value" => value}]
      }
    }

  defp get_method, do: %{"type" => "method", "operator" => "equals", "value" => "GET"}

  defp choice(steps),
    do: %{
      "id" => "settle",
      "type" => "choice",
      "branches" => [%{"when" => [get_method()], "steps" => steps}]
    }

  defp set_header(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  # The shape the demo's consumer settled each message with.
  defp settle_steps,
    do: [call("work"), choice([note("done ${input.item}")]), returns("${var.seen}")]

  defp loop(fields),
    do:
      Map.merge(
        %{
          "id" => "loop",
          "type" => "for_each",
          "settings" => %{
            "each" => %{"in" => "vars", "name" => "list"},
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
          }
        },
        fields
      )

  defp run(tenant, step) do
    p =
      caller(tenant, %{
        on_receive: [list(~s(["a","b","c"])), step, set_header("show", "X-Out", "${var.out}")]
      })

    Runner.run_request(p, @request)
  end

  defp work(tenant), do: stored(tenant, "work", %{implementation: [returns("ok")]})

  defp entry(result, id), do: Enum.find(List.flatten(result.outcomes), &(&1.id == id))

  describe "a For each" do
    test "an inline loop decides a Choice after a Call and runs its steps", %{tenant: t} do
      cache(t, [work(t)])

      result = run(t, loop(%{"steps" => settle_steps()}))

      assert result.status == :cont
      out = result.message.headers["X-Out"]
      assert out =~ "done a"
      assert out =~ "done b"
      assert out =~ "done c"

      # Its steps are this pipeline's, no call of it (`CalledExecutions`).
      assert %{summary: %{inline: true}} = entry(result, "loop")
    end

    test "a loop over a called pipeline does the same", %{tenant: t} do
      cache(t, [work(t), stored(t, "each", %{implementation: settle_steps()})])

      result =
        run(t, loop(%{"settings" => Map.put(loop(%{})["settings"], "pipeline_id", "each")}))

      assert result.status == :cont
      assert result.message.headers["X-Out"] =~ "done a"
      assert result.message.headers["X-Out"] =~ "done c"
    end

    test "records the branch and the step in it for each element", %{tenant: t} do
      cache(t, [work(t)])

      calls = entry(run(t, loop(%{"steps" => settle_steps()})), "loop").calls

      for index <- 0..2 do
        mine =
          calls
          |> Enum.filter(&(&1.summary[:item] == index))
          |> Enum.flat_map(&Map.get(&1, :calls, []))

        assert Enum.any?(mine, &match?(%{id: "settle", outcome: :branched, branch: 0}, &1))
        assert Enum.any?(mine, &match?(%{id: "note", outcome: :applied}, &1))
      end
    end
  end

  test "a cache keyed on the body is bypassed in a head-phase loop, and its steps run",
       %{tenant: t} do
    cache = %{
      "id" => "c1",
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => %{"key" => "${body}"},
      "steps" => [note("cached ${input.item}")]
    }

    result = run(t, loop(%{"steps" => [cache, returns("${var.seen}")]}))

    assert result.status == :cont
    assert result.message.headers["X-Out"] =~ "cached a"
    assert result.message.headers["X-Out"] =~ "cached c"

    inner =
      result
      |> entry("loop")
      |> Map.get(:calls)
      |> Enum.flat_map(&Map.get(&1, :calls, []))

    assert Enum.any?(
             inner,
             &match?(%{id: "c1", outcome: :bypass, cache: %{reason: "key_unresolved"}}, &1)
           )
  end

  test "outside a loop the Choice still waits for the body phase", %{tenant: t} do
    cache(t, [work(t)])

    p = caller(t, %{on_receive: [call("work"), choice([note("x")])]})

    head = Runner.run_request(p, @request)

    assert head.status == :cont
    refute Enum.any?(List.flatten(head.outcomes), &(&1.id in ["settle", "note"]))
  end

  test "an Async step's run in place decides it too", %{tenant: t} do
    cache(t, [work(t)])

    async = %{
      "id" => "later",
      "type" => "async",
      "settings" => %{"proxy_user_id" => "0192f0c4-0000-7000-8000-000000000001"},
      "steps" => [call("work"), choice([note("ran")]), returns("${var.seen}")]
    }

    p = caller(t, %{on_receive: [async]})
    result = Runner.run_request(p, Map.put(@request, :pipeline_dry_run, true))

    calls = entry(result, "later").calls
    assert Enum.any?(calls, &match?(%{id: "note", outcome: :applied}, &1))
  end
end
