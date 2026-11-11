defmodule AlterneraProxy.Pipelines.Constructs.ForEachTest do
  @moduledoc """
  A `for_each` step runs another pipeline once per element of an array: the
  callee reads `item` and `index`, the results come back in order, what an
  iteration does to the message is dropped, and failures, limits and the
  record work as `Constructs.ForEach` says.

  The callee comes from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Constructs.ForEach
  alias AlterneraProxy.Pipelines.Runner

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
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

  # A Script that puts the JSON text `value` in the variable `name`, decoded.
  defp var(name, value),
    do: %{
      "id" => "set-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return json.decode('#{value}')",
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => name}}]
      }
    }

  defp for_each(settings) do
    %{
      "id" => "loop",
      "type" => "for_each",
      "settings" =>
        Map.merge(
          %{
            "pipeline_id" => "each",
            "each" => %{"in" => "vars", "name" => "list"},
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
          },
          settings
        )
    }
  end

  defp returns(value),
    do: %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => value}}

  defp set_header(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  # Runs [`list` set, the step, the result copied to a header].
  defp run(tenant, list, step) do
    p =
      caller(tenant, %{
        on_receive: [
          var("list", list),
          step,
          set_header("show", "X-Out", "${var.out}")
        ]
      })

    Runner.run_request(p, @request)
  end

  defp loop_entry(result), do: Enum.find(List.flatten(result.outcomes), &(&1.id == "loop"))

  describe "settings" do
    test "need a pipeline and an array, and take only known values" do
      each = %{"in" => "vars", "name" => "list"}

      assert {:ok, %{on_item_error: :stop, max_items: 100}} =
               ForEach.init(%{"pipeline_id" => "p", "each" => each})

      # No pipeline: the loop's own steps run instead, which only the node
      # holds; FlowCheck refuses a loop with neither (`ForEachInlineTest`).
      assert {:ok, %{pipeline_id: nil}} = ForEach.init(%{"each" => each})
      assert {:error, [_]} = ForEach.init(%{"pipeline_id" => 7, "each" => each})

      assert {:error, ["For each: each: name the array it runs over"]} =
               ForEach.init(%{"pipeline_id" => "p"})

      assert {:error, ["For each: max_items is a whole number" <> _]} =
               ForEach.init(%{"pipeline_id" => "p", "each" => each, "max_items" => 1001})

      assert {:error, ["For each: on_item_error is stop or collect" <> _]} =
               ForEach.init(%{"pipeline_id" => "p", "each" => each, "on_item_error" => "skip"})

      assert {:error, ["For each: input 2: every iteration sets item and index itself"]} =
               ForEach.init(%{
                 "pipeline_id" => "p",
                 "each" => each,
                 "inputs" => [
                   %{"name" => "a", "value" => "x"},
                   %{"name" => "item", "value" => "x"}
                 ]
               })
    end

    test "name the plugin and the place in a refused Each, input or To row" do
      each = %{"in" => "vars", "name" => "list"}

      assert {:error, ["For each: input 2: a is passed twice"]} =
               ForEach.init(%{
                 "pipeline_id" => "p",
                 "each" => each,
                 "inputs" => [%{"name" => "a", "value" => "x"}, %{"name" => "a", "value" => "y"}]
               })

      assert {:error, ["For each: each: a variable needs a name" <> _]} =
               ForEach.init(%{"pipeline_id" => "p", "each" => %{"in" => "vars", "name" => ""}})

      assert {:error, ["For each: To row 1 (size): no output" <> _]} =
               ForEach.init(%{
                 "pipeline_id" => "p",
                 "each" => each,
                 "targets" => [%{"output" => "size", "to" => %{"in" => "vars", "name" => "n"}}]
               })
    end

    test "run in the head phase unless they read the side's body" do
      vars = %{"in" => "vars", "name" => "list"}
      body = %{"in" => "request_body"}

      {:ok, head} = ForEach.init(%{"pipeline_id" => "p", "each" => vars})
      {:ok, held} = ForEach.init(%{"pipeline_id" => "p", "each" => body})

      assert ForEach.requirements(head) == [:request]
      assert ForEach.requirements(held) == [:request_body]
    end
  end

  describe "a run" do
    test "gives each element to the callee and keeps the results in order", %{tenant: t} do
      cache(t, [
        stored(t, "each", %{implementation: [returns("${input.index}:${input.item}")]})
      ])

      result = run(t, ~s(["a","b","c"]), for_each(%{}))

      assert result.status == :cont
      assert result.message.headers["X-Out"] =~ "0:a"
      assert result.message.headers["X-Out"] =~ "2:c"

      entry = loop_entry(result)
      assert entry.summary.items == 3
      assert entry.summary.failed == 0
      assert Enum.map(entry.calls, & &1.summary.item) == [0, 1, 2]
    end

    test "its outcome holds the shared inputs, without an element's", %{tenant: t} do
      cache(t, [stored(t, "each", %{implementation: [returns("${input.item}")]})])

      step = for_each(%{"inputs" => [%{"name" => "shared", "value" => "s"}]})
      entry = loop_entry(run(t, ~s(["a","b"]), step))

      assert entry.inputs == %{"shared" => "s"}
      assert [%{inputs: %{"shared" => "s", "item" => "a", "index" => 0}} | _] = entry.calls
    end

    test "its outcome has no inputs when none are shared", %{tenant: t} do
      cache(t, [stored(t, "each", %{implementation: [returns("x")]})])

      refute Map.has_key?(loop_entry(run(t, ~s(["a"]), for_each(%{}))), :inputs)
    end

    test "an empty array runs nothing", %{tenant: t} do
      cache(t, [stored(t, "each", %{implementation: [returns("x")]})])

      result = run(t, "[]", for_each(%{}))

      assert result.status == :cont
      assert loop_entry(result).summary.items == 0
    end

    test "drops what an iteration does to the message", %{tenant: t} do
      header = set_header("hdr", "X-Leak", "1")

      cache(t, [stored(t, "each", %{implementation: [header, returns("x")]})])

      result = run(t, ~s(["a"]), for_each(%{}))

      assert result.status == :cont
      refute Map.has_key?(result.message.headers, "X-Leak")
    end

    test "refuses what is not an array, and too many elements", %{tenant: t} do
      cache(t, [stored(t, "each", %{implementation: [returns("x")]})])

      capture_log(fn ->
        assert %{status: :error, error: %{type: "invalid_items"}} =
                 run(t, ~s({"a":1}), for_each(%{}))

        assert %{status: :error, error: %{type: "too_many_items"}} =
                 run(t, "[1,2,3]", for_each(%{"max_items" => 2}))
      end)
    end

    test "fails not_found once when the callee is gone", %{tenant: t} do
      cache(t, [])

      capture_log(fn ->
        assert %{status: :error, error: %{type: "not_found"}} = run(t, "[1,2]", for_each(%{}))
      end)
    end
  end

  describe "an inline loop" do
    defp inline(steps, settings \\ %{}) do
      settings
      |> for_each()
      |> update_in(["settings"], &Map.delete(&1, "pipeline_id"))
      |> Map.put("steps", steps)
    end

    test "runs its own steps once per element, in order", %{tenant: t} do
      result = run(t, ~s(["a","b"]), inline([returns("${input.index}:${input.item}")]))

      assert result.status == :cont
      assert result.message.headers["X-Out"] =~ "0:a"
      assert result.message.headers["X-Out"] =~ "1:b"

      entry = loop_entry(result)
      assert entry.summary.items == 2
      assert Enum.map(entry.calls, & &1.summary.item) == [0, 1]
    end

    test "drops what an iteration does to the message", %{tenant: t} do
      step = inline([set_header("hdr", "X-Leak", "1"), returns("x")])

      result = run(t, ~s(["a"]), step)

      assert result.status == :cont
      refute Map.has_key?(result.message.headers, "X-Leak")
    end

    test "gets a variable the loop passes as an input", %{tenant: t} do
      inputs = [%{"name" => "whole", "from" => %{"in" => "vars", "name" => "list"}}]
      step = inline([returns("seen ${input.whole}")], %{"inputs" => inputs})

      result = run(t, ~s(["a"]), step)

      assert result.status == :cont
      assert result.message.headers["X-Out"] =~ "seen"
      assert result.message.headers["X-Out"] =~ "a"
    end

    test "starts each element with no variables", %{tenant: t} do
      keep = %{
        "id" => "keep",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return vars.seen or 'fresh'",
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "seen"}}]
        }
      }

      result = run(t, ~s(["a","b"]), inline([keep, returns("${var.seen}")]))

      assert result.status == :cont
      assert length(String.split(result.message.headers["X-Out"], "fresh")) == 3
    end

    test "fails the step as a called pipeline's failure does", %{tenant: t} do
      fail = %{"id" => "no", "plugin" => "fail", "settings" => %{"message" => "nope"}}

      log = capture_log(fn -> send(self(), {:result, run(t, ~s(["a"]), inline([fail]))}) end)

      assert_received {:result, result}
      assert result.status != :cont
      assert is_binary(log)
    end
  end

  describe "a failed iteration" do
    setup %{tenant: t} do
      choice = %{
        "id" => "fails",
        "type" => "choice",
        "branches" => [
          %{
            "id" => "b",
            "when" => [%{"type" => "input", "name" => "item", "value" => "bad"}],
            "steps" => [
              %{
                "id" => "boom",
                "plugin" => "fail",
                "settings" => %{"type" => "oops", "message" => "boom"}
              }
            ]
          }
        ]
      }

      cache(t, [stored(t, "each", %{implementation: [choice, returns("ok")]})])
      :ok
    end

    test "stops the step by default, naming the element", %{tenant: t} do
      capture_log(fn ->
        result = run(t, ~s(["good","bad","good"]), for_each(%{}))

        assert result.status == :error
        assert result.error.type == "oops"
        assert result.error.message =~ "element 1"
        assert loop_entry(result).outcome == :failed
      end)
    end

    test "with collect goes on, and reports it in the errors output", %{tenant: t} do
      capture_log(fn ->
        step =
          for_each(%{
            "on_item_error" => "collect",
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}},
              %{"output" => "errors", "to" => %{"in" => "vars", "name" => "bad"}}
            ]
          })

        result = run(t, ~s(["good","bad","good"]), step)

        assert result.status == :cont
        entry = loop_entry(result)
        assert entry.summary.items == 3
        assert entry.summary.failed == 1
      end)
    end
  end

  describe "a loop over the body" do
    defp over_body(tenant, json) do
      step =
        for_each(%{
          "each" => %{"in" => "request_body", "path" => "orders"},
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
        })

      p = caller(tenant, %{on_receive: [step]})
      exchange = Runner.exchange(Runner.run_request(p, @request).message)
      Runner.run_body([p], :request_body, json, "application/json", exchange)
    end

    test "still runs the callee's Return", %{tenant: t} do
      cache(t, [stored(t, "each", %{implementation: [returns("got ${input.item}")]})])

      result = over_body(t, ~s({"orders":["a","b"]}))

      assert result.status == :cont
      assert loop_entry(result).summary.items == 2
      assert Enum.map(loop_entry(result).calls, & &1.summary.item) == [0, 1]
    end

    test "still fails on the callee's Fail", %{tenant: t} do
      boom = %{
        "id" => "boom",
        "plugin" => "fail",
        "settings" => %{"type" => "oops", "message" => "boom"}
      }

      cache(t, [stored(t, "each", %{implementation: [boom]})])

      capture_log(fn ->
        result = over_body(t, ~s({"orders":["a"]}))
        assert result.status == :error
        assert result.error.type == "oops"
      end)
    end
  end

  test "an iteration that answers fails the step", %{tenant: t} do
    respond = %{"id" => "r", "plugin" => "respond", "settings" => %{"status" => 200}}
    cache(t, [stored(t, "each", %{implementation: [respond]})])

    capture_log(fn ->
      assert %{status: :error, error: %{type: "invalid_result"}} =
               run(t, "[1]", for_each(%{}))
    end)
  end

  test "keeps nothing of an iteration under its scope", %{tenant: t} do
    cache(t, [
      stored(t, "each", %{implementation: [var("kept", ~s(["x"])), returns("x")]})
    ])

    result = run(t, "[1,2,3]", for_each(%{}))

    assert result.status == :cont
    refute Enum.any?(Map.keys(result.exchange.var_scopes), &(&1 =~ "#item-"))
    refute Enum.any?(Map.keys(result.exchange.steps), fn {_id, scope} -> scope =~ "#item-" end)
  end

  test "the record keeps the first iterations and every failed one", %{tenant: t} do
    cache(t, [stored(t, "each", %{implementation: [returns("x")]})])

    result = run(t, Jason.encode!(Enum.to_list(1..30)), for_each(%{}))

    entry = loop_entry(result)
    assert entry.summary.items == 30
    assert length(entry.calls) == 20
  end

  test "stops when the budget is spent", %{tenant: t} do
    # Many cheap elements, not a few slow ones: a single element must end
    # well inside the 150 ms so that For each, between elements, is what
    # stops the run. With 300,000 steps an element, a slow CI runner spent
    # the budget inside one script and its own limit fired instead.
    slow = %{
      "id" => "slow",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "local s = 0 for i = 1, 30000 do s = s + i end return s",
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "s"}}]
      }
    }

    cache(t, [stored(t, "each", %{implementation: [slow]})])

    p =
      caller(t, %{
        on_receive: [
          var("list", Jason.encode!(Enum.to_list(1..1000))),
          for_each(%{"max_items" => 1000})
        ]
      })

    capture_log(fn ->
      result = Runner.run_request(Map.put(p, :deadline_ms, 150), @request)
      assert result.status == :error
      assert result.error.type == "deadline"
      assert result.error.message =~ "element"
    end)
  end
end
