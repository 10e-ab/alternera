defmodule AlterneraProxyWeb.PipelinesLive.FlowGraphTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.FlowGraph

  defp step(plugin, extra \\ %{}), do: Map.merge(%{"plugin" => plugin, "settings" => %{}}, extra)

  test "the three sections in flow order, On error apart" do
    flow =
      FlowGraph.build(%{
        "before" => [step("fail", %{"id" => "deny"})],
        "implementation" => [step("upstream", %{"id" => "upstream"})],
        "after" => [],
        "on_error" => [step("respond", %{"id" => "answer"})]
      })

    assert Enum.map(flow.sections, & &1.key) == [:before, :implementation, :after]
    assert [%{id: "deny", kind: :step, pivot?: false}] = Enum.at(flow.sections, 0).nodes
    assert [%{id: "upstream", pivot?: true, name: name}] = Enum.at(flow.sections, 1).nodes
    assert is_binary(name)
    assert Enum.at(flow.sections, 2).nodes == []
    assert [%{id: "answer"}] = flow.on_error.nodes
  end

  test "a For each that holds its own steps has a lane, list path/each; one that calls has none" do
    loop = %{
      "id" => "loop",
      "type" => "for_each",
      "settings" => %{},
      "steps" => [step("return", %{"id" => "inside"})]
    }

    [node] = FlowGraph.build(%{"before" => [loop]}).sections |> hd() |> Map.fetch!(:nodes)

    assert node.kind == :step
    assert [%{list: "before/0/each", nodes: [%{id: "inside"}]}] = node.lanes

    called = %{"id" => "called", "type" => "for_each", "settings" => %{"pipeline_id" => "p"}}
    [node] = FlowGraph.build(%{"before" => [called]}).sections |> hd() |> Map.fetch!(:nodes)
    assert node.lanes == []

    parked = Map.put(called, "parked_steps", [step("return", %{"id" => "inside"})])
    [node] = FlowGraph.build(%{"before" => [parked]}).sections |> hd() |> Map.fetch!(:nodes)
    assert node.lanes == []
  end

  test "a choice has a lane per branch, then Otherwise" do
    choice = %{
      "type" => "choice",
      "id" => "by-method",
      "branches" => [
        %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => [step("fail")]},
        %{"description" => "Writes", "when" => [], "steps" => []}
      ],
      "otherwise" => [step("fail"), step("fail")]
    }

    [node] = FlowGraph.build(%{"before" => [choice]}).sections |> hd() |> Map.fetch!(:nodes)

    assert node.kind == :choice

    assert [
             %{label: "method GET", nodes: [_]},
             %{label: "Writes"},
             %{label: "Otherwise", nodes: [_, _]}
           ] =
             node.lanes
  end

  test "a try has its body then a lane per catch" do
    try_node = %{
      "type" => "try",
      "steps" => [step("upstream")],
      "catches" => [%{"errors" => ["timeout"], "then" => "propagate", "steps" => []}]
    }

    [node] =
      FlowGraph.build(%{"implementation" => [try_node]}).sections
      |> Enum.at(1)
      |> Map.fetch!(:nodes)

    assert node.pivot?

    assert [%{label: "Try"}, %{label: "Catch timeout", title: "Catch timeout, then propagate"}] =
             node.lanes
  end

  test "a directional step is summed up for the side its section gives it" do
    check = fn id ->
      step("validate_api", %{"id" => id, "settings" => %{"api_definition" => "Pets"}})
    end

    flow =
      FlowGraph.build(%{
        "before" => [check.("in")],
        "after" => [
          check.("out"),
          %{"type" => "try", "steps" => [check.("inner")], "catches" => []},
          # A branch's path has a colon of its own: "after/2/branch:0/0".
          %{"type" => "choice", "branches" => [%{"when" => [], "steps" => [check.("branched")]}]}
        ]
      })

    summary = fn id -> flow |> FlowGraph.find_by_id(id) |> Map.fetch!(:summary) end

    assert summary.("in") =~ "Checks the request against API definition Pets"
    assert summary.("out") =~ "Checks the response against API definition Pets"
    assert summary.("inner") =~ "Checks the response against API definition Pets"
    assert summary.("branched") =~ "Checks the response against API definition Pets"
    # The editor's settings stay as stored: the side is not one of them.
    refute Map.has_key?(FlowGraph.find_by_id(flow, "out").settings, "direction")
  end

  test "a cache around the Upstream and the Upstream in it are the pivot" do
    cache = %{
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => %{"key" => "k"},
      "steps" => [step("upstream")]
    }

    [node] =
      FlowGraph.build(%{"implementation" => [cache]}).sections |> Enum.at(1) |> Map.fetch!(:nodes)

    assert node.pivot?
    assert [%{nodes: [%{pivot?: true}]}] = node.lanes
  end

  test "a disabled step says so, an unknown plugin is not installed" do
    flow = FlowGraph.build(%{"before" => [step("fail", %{"enabled" => false}), step("nope")]})

    assert [%{disabled?: true, note: "disabled"}, %{note: "not installed", name: "nope"}] =
             hd(flow.sections).nodes
  end

  test "called_ids finds Call steps at any depth" do
    call = step("call", %{"settings" => %{"pipeline_id" => "p-1"}})
    choice = %{"type" => "choice", "branches" => [%{"when" => [], "steps" => [call]}]}

    assert FlowGraph.called_ids(FlowGraph.build(%{"after" => [choice]})) == ["p-1"]
  end

  test "a Script names what it calls, at any depth" do
    script =
      step("script", %{
        "settings" => %{"source" => ~s|pcall(pipeline.call, "tax") pipeline.call("fee")|}
      })

    choice = %{"type" => "choice", "branches" => [%{"when" => [], "steps" => [script]}]}
    flow = FlowGraph.build(%{"after" => [choice]})

    assert FlowGraph.script_targets(flow) == ["tax", "fee"]
    assert FlowGraph.called_ids(flow) == []
    assert FlowGraph.call_nodes(flow) == []

    # Each pipeline the script calls is a callee the flow can draw in it.
    assert FlowGraph.callee_nodes(flow) == [
             {"after/0/branch:0/0#0", "tax"},
             {"after/0/branch:0/0#1", "fee"}
           ]

    assert FlowGraph.callee_owner("after/0/branch:0/0#1") == "after/0/branch:0/0"
    assert FlowGraph.callee_owner("after/0") == "after/0"
  end

  test "script_callee_runs takes each drawn callee's last call from a Script's entries" do
    calls = %{
      "after/0" => %{scope: "c0", pipeline: %{id: "p-call"}},
      "after/1#0" => %{scope: "c1", pipeline: %{id: "p-tax"}},
      "after/1#1" => %{scope: "c2", pipeline: %{id: "p-fee"}}
    }

    entries = [
      %{summary: %{pipeline_id: "p-tax"}, calls: [%{path: "implementation/0", n: 1}]},
      %{"summary" => %{"pipeline_id" => "p-tax"}, "calls" => [%{path: "implementation/0", n: 2}]}
    ]

    assert FlowGraph.script_callee_runs(calls, "after/1", entries) == [
             {"c1", [%{path: "implementation/0", n: 2}]}
           ]

    # A Call step's own frame is not a Script's callee.
    assert FlowGraph.script_callee_runs(calls, "after/0", entries) == []
  end

  test "every node has a unique path, and find/2 reaches it at any depth" do
    choice = %{"type" => "choice", "branches" => [%{"when" => [], "steps" => [step("fail")]}]}
    flow = FlowGraph.build(%{"before" => [step("fail")], "after" => [step("fail"), choice]})

    assert %{path: "before/0"} = FlowGraph.find(flow, "before/0")
    assert %{kind: :step, path: "after/1/branch:0/0"} = FlowGraph.find(flow, "after/1/branch:0/0")
    assert FlowGraph.find(flow, "after/9") == nil
  end

  test "conditions_text cuts long values and marks negation" do
    conditions = [
      %{
        "type" => "header",
        "field" => "x-env",
        "operator" => "equals",
        "value" => String.duplicate("a", 40)
      },
      %{"type" => "method", "value" => "GET", "negate" => true}
    ]

    text = FlowGraph.conditions_text(conditions, 10)
    assert text =~ "header x-env equals aaaaaaaaa…"
    assert text =~ " and not method GET"
  end

  test "split_scope/1 takes only a wrapper's w<n>: prefix as a scope" do
    alias AlterneraProxyWeb.PipelinesLive.FlowState

    assert FlowState.split_scope("w0:before/1") == {"w0", "before/1"}
    assert FlowState.split_scope("w12:after/0/catch:1/0") == {"w12", "after/0/catch:1/0"}
    assert FlowState.split_scope("before/0/branch:1/0") == {nil, "before/0/branch:1/0"}
    assert FlowState.split_scope("request") == {nil, "request"}
  end

  test "every node carries its own context use, under any scope" do
    choice = %{
      "type" => "choice",
      "id" => "pick",
      "branches" => [
        %{
          "when" => [%{"type" => "context", "name" => "tier", "operator" => "exists"}],
          "steps" => [
            step("respond", %{"id" => "answer", "settings" => %{"body" => "${context.id}"}})
          ]
        }
      ]
    }

    flow =
      FlowGraph.build(
        %{
          "before" => [
            choice,
            step("fail", %{
              "id" => "write",
              "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => "id"}}]
            }),
            step("fail", %{"id" => "plain"})
          ]
        },
        scope: "w0"
      )

    assert FlowGraph.find(flow, "w0:before/0").context.reads == ["tier"]
    assert FlowGraph.find(flow, "w0:before/0/branch:0/0").context.reads == ["id"]
    assert FlowGraph.find(flow, "w0:before/1").context.writes == ["id"]

    assert FlowGraph.find(flow, "w0:before/2").context ==
             %{reads: [], writes: [], whole?: false}
  end
end
