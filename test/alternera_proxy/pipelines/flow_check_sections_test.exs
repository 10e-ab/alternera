defmodule AlterneraProxy.Pipelines.FlowCheckSectionsTest do
  @moduledoc """
  `Pipelines.FlowCheck`: what a write of a pipeline's sections (Before,
  Implementation, After) and On error must hold, at every depth, on either
  side of the pivot, and the messages that name the section and the node
  (`"<section> step <id>: …"`). The pivot's own rules are in
  `FlowCheckTest`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.PluginRegistry

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"A" => "1"}}]}
  }

  @pivot %{"id" => "next", "plugin" => "continue"}

  defp check(lists, stored \\ %{}), do: FlowCheck.check(lists, stored, [])

  # The request side: Before, with a Continue as the Implementation (paths before/0 on).
  defp request(nodes), do: %{"before" => nodes, "implementation" => [@pivot]}

  # The response side: After, with a Continue as the Implementation (paths after/0 on).
  defp response(nodes), do: %{"implementation" => [@pivot], "after" => nodes}

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))

  defp choice(branches, extra \\ %{}),
    do: Map.merge(%{"type" => "choice", "branches" => branches}, extra)

  defp branch(conditions, steps \\ []), do: %{"when" => conditions, "steps" => steps}

  defp try_node(steps, catches), do: %{"type" => "try", "steps" => steps, "catches" => catches}

  defp method_is(method), do: %{"type" => "method", "value" => method}

  test "accepted sections come back normalized, every node with an id" do
    assert {:ok, %{"before" => [step], "implementation" => [_pivot]}} = check(request([@header]))

    assert step["id"] == "rewrite-1"
  end

  test "ids are unique across the sections, On error and depths" do
    a = Map.put(@header, "id", "same")

    assert [
             "after step after/0: id \"same\" is already used by before step before/0"
           ] =
             messages(check(%{"before" => [a], "implementation" => [@pivot], "after" => [a]}))

    assert [
             "on_error step on_error/0: id \"same\" is already used by before step before/0"
           ] =
             messages(check(%{"before" => [a], "implementation" => [@pivot], "on_error" => [a]}))

    nested = choice([branch([method_is("GET")], [a])], %{"id" => "c"})
    assert [message] = messages(check(request([a, nested])))
    assert message =~ "already used"
  end

  test "the stored lists a write does not change count for uniqueness" do
    stored = %{on_error: [Map.put(@header, "id", "taken")]}

    assert {:error, [{:before, message}]} =
             FlowCheck.check(request([Map.put(@header, "id", "taken")]), stored,
               unchanged: stored
             )

    assert message =~ "already used"
  end

  test "a refused To row names the step and the row" do
    to = %{"in" => "vars", "name" => "out"}

    transform = %{
      "id" => "shape",
      "plugin" => "transform",
      "settings" => %{"actions" => [], "targets" => [%{"output" => "size", "to" => to}]}
    }

    assert [message] = messages(check(response([transform])))
    assert message =~ "after step shape: Transform: To row 1: "
  end

  test "a head-only step inside a choice that waits for the body is refused" do
    body_step = %{
      "id" => "check",
      "plugin" => "validate",
      "settings" => %{"schema" => %{"type" => "object"}}
    }

    var = %{"type" => "var", "name" => "x", "operator" => "exists"}

    waiting = %{
      "id" => "after-body",
      "type" => "choice",
      "branches" => [%{"when" => [var], "steps" => [Map.put(@header, "id", "tag")]}]
    }

    assert [message] = messages(check(request([body_step, waiting])))
    assert message =~ "before step tag: this step runs on the head"

    # Before the body step the choice is decided on the head: no refusal.
    assert {:ok, _} = check(request([waiting, body_step]))
  end

  test "Configuration only on the request side" do
    config = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}
    assert {:ok, _} = check(request([config]))
    assert [message] = messages(check(response([config])))

    # The side is named by its section now: the request side is Before.
    assert message =~
             "after step after/0: a Configuration step stands on Before (or Implementation's own steps) only"

    assert [message] = messages(check(%{"on_error" => [config]}))
    assert message =~ "on_error step on_error/0: a Configuration step stands on Before"
  end

  # The pivots' own place (sides [:pivot]) is FlowCheckTest's rule 1.
  test "the side rule is each plugin's sides/0" do
    lists = %{request: &request/1, response: &response/1, on_error: &%{"on_error" => &1}}

    for plugin <- PluginRegistry.all(),
        plugin.sides() != [:pivot],
        side <- [:request, :response, :on_error] -- plugin.sides() do
      step = %{"plugin" => plugin.__plugin__().id, "settings" => %{}}
      result = check(Map.fetch!(lists, side).([step]))
      assert Enum.any?(messages(result), &(&1 =~ "step stands on")), inspect({plugin, side})
    end
  end

  test "on_error is continue (or fail, the default); timeout_ms is 1..600000" do
    assert {:ok, %{"before" => [step]}} =
             check(request([Map.put(@header, "on_error", "continue")]))

    assert step["on_error"] == "continue"

    assert {:ok, %{"before" => [step]}} =
             check(request([Map.put(@header, "on_error", "fail")]))

    refute Map.has_key?(step, "on_error")

    assert [message] = messages(check(request([Map.put(@header, "on_error", "retry")])))
    assert message =~ "on_error must be"

    assert {:ok, _} = check(request([Map.put(@header, "timeout_ms", 600_000)]))
    assert [message] = messages(check(request([Map.put(@header, "timeout_ms", 0)])))
    assert message =~ "timeout_ms"
    assert [_] = messages(check(request([Map.put(@header, "timeout_ms", 600_001)])))
  end

  test "a stored direction is refused: the side is the phase" do
    step = put_in(@header, ["settings", "direction"], "request")
    assert [message] = messages(check(request([step])))
    assert message =~ "settings take no direction"
  end

  test "a plugin's own refusal names the node" do
    bad = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "nope"}]},
      "id" => "broken"
    }

    assert [message] = messages(check(request([bad])))
    assert message =~ "before step broken:"
  end

  test "Rewrite in After is checked as a response step" do
    path_rewrite = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "path", "action" => "rewrite", "value" => "/x"}]}
    }

    assert {:ok, _} = check(request([path_rewrite]))
    assert [_] = messages(check(response([path_rewrite])))
  end

  describe "containers" do
    test "a valid choice and try" do
      lists =
        request([
          choice([branch([method_is("GET")], [@header])], %{"otherwise" => [@header]}),
          try_node([@header], [
            %{"errors" => ["timeout", "*"], "steps" => [], "then" => "propagate"}
          ])
        ])

      assert {:ok, %{"before" => [choice, try_node]}} = check(lists)
      assert choice["id"] == "choice-1"
      assert try_node["id"] == "try-1"
    end

    test "a choice needs a branch, a branch a condition" do
      assert [m] = messages(check(request([choice([])])))
      assert m =~ "at least one branch"

      assert [m] = messages(check(request([choice([branch([])])])))
      assert m =~ "at least one condition"
    end

    test "a try needs a catch; a catch a then of continue or propagate; error types are slugs" do
      assert [m] = messages(check(request([try_node([], [])])))
      assert m =~ "at least one catch"

      assert [m] = messages(check(request([try_node([], [%{"steps" => []}])])))
      assert m =~ ~s(then must be "continue" or "propagate")

      assert [m] =
               messages(
                 check(
                   request([
                     try_node([], [
                       %{"steps" => [], "then" => "continue", "errors" => ["Not A Slug"]}
                     ])
                   ])
                 )
               )

      assert m =~ "is not a slug"
    end

    test "containers carry no policy, no timeout and no unknown key" do
      assert [m] =
               messages(
                 check(
                   request([
                     choice([branch([method_is("GET")])], %{"on_error" => "continue"})
                   ])
                 )
               )

      assert m =~ "on_error is not part of this node"

      assert [m] =
               messages(
                 check(
                   request([
                     try_node([], [%{"steps" => [], "then" => "continue", "x" => 1}])
                   ])
                 )
               )

      assert m =~ "x is not part of this node"
    end

    test "an unknown node type is refused" do
      assert [m] = messages(check(request([%{"type" => "parallel"}])))
      assert m =~ "unknown node type"
    end

    test "steps inside containers are checked like any other" do
      bad = put_in(@header, ["settings", "direction"], "request")

      assert [m] =
               messages(check(request([choice([branch([method_is("GET")], [bad])])])))

      assert m =~ "before step before/0/branch:0/0: settings take no direction"
    end
  end

  describe "branch and catch conditions" do
    test "body conditions are refused" do
      body = %{"type" => "request_body", "operator" => "contains", "value" => "x"}
      assert [m] = messages(check(request([choice([branch([body])])])))
      assert m =~ "cannot be decided on a body"
    end

    test "an unknown type is refused" do
      assert [m] =
               messages(check(request([choice([branch([%{"type" => "moon_phase"}])])])))

      assert m =~ "unknown condition type"
    end

    test "var and error conditions are accepted anywhere" do
      var = %{"type" => "var", "name" => "kind", "operator" => "equals", "value" => "a"}
      error = %{"type" => "error", "name" => "type", "operator" => "equals", "value" => "timeout"}
      assert {:ok, _} = check(request([choice([branch([var, error])])]))
    end

    test "a var condition needs a name and a known operator" do
      assert [m] =
               messages(
                 check(
                   request([
                     choice([branch([%{"type" => "var", "operator" => "equals"}])])
                   ])
                 )
               )

      assert m =~ "variable name"

      assert [m] =
               messages(
                 check(
                   request([
                     choice([branch([%{"type" => "var", "name" => "x", "operator" => "gt"}])])
                   ])
                 )
               )

      assert m =~ "operator"
    end

    test "a variable condition's path is text" do
      var = %{"type" => "var", "name" => "order", "operator" => "exists"}

      assert {:ok, _} =
               check(response([choice([branch([Map.put(var, "path", "items.0")])])]))

      assert [m] = messages(check(response([choice([branch([Map.put(var, "path", 1)])])])))
      assert m =~ "the path of a variable condition is text"
    end

    test "an error condition on outputs needs a key" do
      outputs = %{
        "type" => "error",
        "name" => "outputs",
        "operator" => "equals",
        "value" => "404"
      }

      assert {:ok, _} =
               check(%{"on_error" => [choice([branch([Map.put(outputs, "key", "st")])])]})

      assert [m] = messages(check(%{"on_error" => [choice([branch([outputs])])]}))
      assert m =~ "needs a key"
    end

    test "an error condition on cause compares a value only at a path" do
      cause = %{
        "type" => "error",
        "name" => "cause",
        "operator" => "equals",
        "value" => "timeout"
      }

      exists = %{"type" => "error", "name" => "cause", "operator" => "exists"}

      assert {:ok, _} =
               check(%{"on_error" => [choice([branch([Map.put(cause, "path", "type")])])]})

      assert {:ok, _} = check(%{"on_error" => [choice([branch([exists])])]})

      assert [m] = messages(check(%{"on_error" => [choice([branch([cause])])]}))
      assert m =~ "needs a path"
    end

    test "response_status only on the response side and in On error" do
      status = %{"type" => "response_status", "operator" => "class", "value" => "5xx"}
      assert {:ok, _} = check(response([choice([branch([status])])]))
      assert {:ok, _} = check(%{"on_error" => [choice([branch([status])])]})
      assert [m] = messages(check(request([choice([branch([status])])])))
      assert m =~ "cannot be used on the request side"
    end

    test "response_header only on the response side and in On error, with a name and a known operator" do
      header = %{
        "type" => "response_header",
        "name" => "content-type",
        "operator" => "contains",
        "value" => "xml"
      }

      assert {:ok, _} = check(response([choice([branch([header])])]))
      assert {:ok, _} = check(%{"on_error" => [choice([branch([header])])]})
      assert [m] = messages(check(request([choice([branch([header])])])))
      assert m =~ "cannot be used on the request side"

      assert [m] =
               messages(check(response([choice([branch([Map.put(header, "name", "")])])])))

      assert m =~ "needs a header name"

      assert [m] =
               messages(
                 check(response([choice([branch([Map.put(header, "operator", "class")])])]))
               )

      assert m =~ "operator"
    end

    test "catch conditions are checked too" do
      body = %{"type" => "request_body_json", "json_path" => "$.a"}

      assert [_] =
               messages(
                 check(
                   request([
                     try_node([], [%{"when" => [body], "steps" => [], "then" => "continue"}])
                   ])
                 )
               )
    end
  end

  describe "exemptions for stored steps" do
    test "a stored step of a plugin that is not installed may stay, anywhere it moves" do
      unknown = %{"plugin" => "gone", "settings" => %{}, "id" => "gone-1"}
      stored = %{before: [unknown], implementation: [@pivot]}

      assert {:ok, _} = check(response([unknown]), stored)

      assert [m] =
               messages(check(request([Map.put(unknown, "settings", %{"a" => 1})]), stored))

      assert m =~ "is not installed"
    end

    test "an import keeps a step of a plugin that is not installed" do
      unknown = %{"plugin" => "gone", "settings" => %{}}
      assert {:ok, _} = FlowCheck.check(request([unknown]), %{}, import?: true)
    end
  end
end
