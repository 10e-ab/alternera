defmodule ReactiveProxy.Pipelines.SectionsCheckTest do
  @moduledoc """
  `Pipelines.SectionsCheck`: what a write of a pipeline's sections must
  hold, at every depth of every section, and the messages that name the
  section and the node (`"<section> step <id>: …"`).
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Sections
  alias ReactiveProxy.Pipelines.SectionsCheck
  alias ReactiveProxy.Plugins

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"A" => "1"}}]}
  }

  defp check(sections, stored \\ %{}), do: SectionsCheck.check(sections, stored, [])

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))

  defp choice(branches, extra \\ %{}),
    do: Map.merge(%{"type" => "choice", "branches" => branches}, extra)

  defp branch(conditions, steps \\ []), do: %{"when" => conditions, "steps" => steps}

  defp try_node(steps, catches), do: %{"type" => "try", "steps" => steps, "catches" => catches}

  defp method_is(method), do: %{"type" => "method", "value" => method}

  test "accepted sections come back normalized, every node with an id" do
    assert {:ok, %{"on_receive" => [step], "on_send" => []}} =
             check(%{"on_receive" => [@header], "on_send" => []})

    assert step["id"] == "rewrite-1"
  end

  test "ids are unique across sections and depths" do
    a = Map.put(@header, "id", "same")

    assert [
             "on_send step on_send/0: id \"same\" is already used by on_receive step on_receive/0"
           ] =
             messages(check(%{"on_receive" => [a], "on_send" => [a]}))

    nested = choice([branch([method_is("GET")], [a])], %{"id" => "c"})
    assert [message] = messages(check(%{"on_receive" => [a, nested]}))
    assert message =~ "already used"
  end

  test "the stored sections a write does not change count for uniqueness" do
    stored = %{on_send: [Map.put(@header, "id", "taken")]}

    assert {:error, [{:on_receive, message}]} =
             SectionsCheck.check(%{"on_receive" => [Map.put(@header, "id", "taken")]}, stored,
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

    assert [message] = messages(check(%{"on_send" => [transform]}))
    assert message =~ "on_send step shape: Transform: To row 1: "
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

    assert [message] = messages(check(%{"on_receive" => [body_step, waiting]}))
    assert message =~ "on_receive step tag: this step runs on the head"

    # Before the body step the choice is decided on the head: no refusal.
    assert {:ok, _} = check(%{"on_receive" => [waiting, body_step]})
  end

  test "Configuration only in On receive" do
    config = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}
    assert {:ok, _} = check(%{"on_receive" => [config]})
    assert [message] = messages(check(%{"on_send" => [config]}))

    assert message =~
             "on_send step on_send/0: a Configuration step runs in On receive only"

    assert [message] = messages(check(%{"on_error" => [config]}))
    assert message =~ "on_error step on_error/0: a Configuration step runs in On receive only"
  end

  test "the section rule is each plugin's sections/0" do
    for plugin <- Plugins.all(),
        section <- Sections.keys() -- plugin.sections() do
      step = %{"plugin" => plugin.__plugin__().id, "settings" => %{}}
      result = check(%{Atom.to_string(section) => [step]})
      assert Enum.any?(messages(result), &(&1 =~ "step runs in")), inspect({plugin, section})
    end
  end

  test "on_error is continue (or fail, the default); timeout_ms is 1..600000" do
    assert {:ok, %{"on_receive" => [step]}} =
             check(%{"on_receive" => [Map.put(@header, "on_error", "continue")]})

    assert step["on_error"] == "continue"

    assert {:ok, %{"on_receive" => [step]}} =
             check(%{"on_receive" => [Map.put(@header, "on_error", "fail")]})

    refute Map.has_key?(step, "on_error")

    assert [message] = messages(check(%{"on_receive" => [Map.put(@header, "on_error", "retry")]}))
    assert message =~ "on_error must be"

    assert {:ok, _} = check(%{"on_receive" => [Map.put(@header, "timeout_ms", 600_000)]})
    assert [message] = messages(check(%{"on_receive" => [Map.put(@header, "timeout_ms", 0)]}))
    assert message =~ "timeout_ms"
    assert [_] = messages(check(%{"on_receive" => [Map.put(@header, "timeout_ms", 600_001)]}))
  end

  test "a stored direction is refused: the section is the phase" do
    step = put_in(@header, ["settings", "direction"], "request")
    assert [message] = messages(check(%{"on_receive" => [step]}))
    assert message =~ "settings take no direction"
  end

  test "a plugin's own refusal names the node" do
    bad = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "nope"}]},
      "id" => "broken"
    }

    assert [message] = messages(check(%{"on_receive" => [bad]}))
    assert message =~ "on_receive step broken:"
  end

  test "Rewrite in On send is checked as a response step" do
    path_rewrite = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "path", "action" => "rewrite", "value" => "/x"}]}
    }

    assert {:ok, _} = check(%{"on_receive" => [path_rewrite]})
    assert [_] = messages(check(%{"on_send" => [path_rewrite]}))
  end

  describe "containers" do
    test "a valid choice and try" do
      sections = %{
        "on_receive" => [
          choice([branch([method_is("GET")], [@header])], %{"otherwise" => [@header]}),
          try_node([@header], [
            %{"errors" => ["timeout", "*"], "steps" => [], "then" => "propagate"}
          ])
        ]
      }

      assert {:ok, %{"on_receive" => [choice, try_node]}} = check(sections)
      assert choice["id"] == "choice-1"
      assert try_node["id"] == "try-1"
    end

    test "a choice needs a branch, a branch a condition" do
      assert [m] = messages(check(%{"on_receive" => [choice([])]}))
      assert m =~ "at least one branch"

      assert [m] = messages(check(%{"on_receive" => [choice([branch([])])]}))
      assert m =~ "at least one condition"
    end

    test "a try needs a catch; a catch a then of continue or propagate; error types are slugs" do
      assert [m] = messages(check(%{"on_receive" => [try_node([], [])]}))
      assert m =~ "at least one catch"

      assert [m] = messages(check(%{"on_receive" => [try_node([], [%{"steps" => []}])]}))
      assert m =~ ~s(then must be "continue" or "propagate")

      assert [m] =
               messages(
                 check(%{
                   "on_receive" => [
                     try_node([], [
                       %{"steps" => [], "then" => "continue", "errors" => ["Not A Slug"]}
                     ])
                   ]
                 })
               )

      assert m =~ "is not a slug"
    end

    test "containers carry no policy, no timeout and no unknown key" do
      assert [m] =
               messages(
                 check(%{
                   "on_receive" => [
                     choice([branch([method_is("GET")])], %{"on_error" => "continue"})
                   ]
                 })
               )

      assert m =~ "on_error is not part of this node"

      assert [m] =
               messages(
                 check(%{
                   "on_receive" => [
                     try_node([], [%{"steps" => [], "then" => "continue", "x" => 1}])
                   ]
                 })
               )

      assert m =~ "x is not part of this node"
    end

    test "an unknown node type is refused" do
      assert [m] = messages(check(%{"on_receive" => [%{"type" => "parallel"}]}))
      assert m =~ "unknown node type"
    end

    test "steps inside containers are checked like any other" do
      bad = put_in(@header, ["settings", "direction"], "request")

      assert [m] =
               messages(check(%{"on_receive" => [choice([branch([method_is("GET")], [bad])])]}))

      assert m =~ "on_receive step on_receive/0/branch:0/0: settings take no direction"
    end
  end

  describe "branch and catch conditions" do
    test "body conditions are refused" do
      body = %{"type" => "request_body", "operator" => "contains", "value" => "x"}
      assert [m] = messages(check(%{"on_receive" => [choice([branch([body])])]}))
      assert m =~ "cannot be decided on a body"
    end

    test "an unknown type is refused" do
      assert [m] =
               messages(check(%{"on_receive" => [choice([branch([%{"type" => "moon_phase"}])])]}))

      assert m =~ "unknown condition type"
    end

    test "var and error conditions are accepted anywhere" do
      var = %{"type" => "var", "name" => "kind", "operator" => "equals", "value" => "a"}
      error = %{"type" => "error", "name" => "type", "operator" => "equals", "value" => "timeout"}
      assert {:ok, _} = check(%{"on_receive" => [choice([branch([var, error])])]})
    end

    test "a var condition needs a name and a known operator" do
      assert [m] =
               messages(
                 check(%{
                   "on_receive" => [
                     choice([branch([%{"type" => "var", "operator" => "equals"}])])
                   ]
                 })
               )

      assert m =~ "variable name"

      assert [m] =
               messages(
                 check(%{
                   "on_receive" => [
                     choice([branch([%{"type" => "var", "name" => "x", "operator" => "gt"}])])
                   ]
                 })
               )

      assert m =~ "operator"
    end

    test "a variable condition's path is text" do
      var = %{"type" => "var", "name" => "order", "operator" => "exists"}

      assert {:ok, _} =
               check(%{"on_send" => [choice([branch([Map.put(var, "path", "items.0")])])]})

      assert [m] = messages(check(%{"on_send" => [choice([branch([Map.put(var, "path", 1)])])]}))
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

    test "response_status only in On send and On error" do
      status = %{"type" => "response_status", "operator" => "class", "value" => "5xx"}
      assert {:ok, _} = check(%{"on_send" => [choice([branch([status])])]})
      assert {:ok, _} = check(%{"on_error" => [choice([branch([status])])]})
      assert [m] = messages(check(%{"on_receive" => [choice([branch([status])])]}))
      assert m =~ "cannot be used in On receive"
    end

    test "response_header only in On send and On error, with a name and a known operator" do
      header = %{
        "type" => "response_header",
        "name" => "content-type",
        "operator" => "contains",
        "value" => "xml"
      }

      assert {:ok, _} = check(%{"on_send" => [choice([branch([header])])]})
      assert {:ok, _} = check(%{"on_error" => [choice([branch([header])])]})
      assert [m] = messages(check(%{"on_receive" => [choice([branch([header])])]}))
      assert m =~ "cannot be used in On receive"

      assert [m] =
               messages(check(%{"on_send" => [choice([branch([Map.put(header, "name", "")])])]}))

      assert m =~ "needs a header name"

      assert [m] =
               messages(
                 check(%{"on_send" => [choice([branch([Map.put(header, "operator", "class")])])]})
               )

      assert m =~ "operator"
    end

    test "catch conditions are checked too" do
      body = %{"type" => "request_body_json", "json_path" => "$.a"}

      assert [_] =
               messages(
                 check(%{
                   "on_receive" => [
                     try_node([], [%{"when" => [body], "steps" => [], "then" => "continue"}])
                   ]
                 })
               )
    end
  end

  describe "exemptions for stored steps" do
    test "a stored step of a plugin that is not installed may stay, anywhere it moves" do
      unknown = %{"plugin" => "gone", "settings" => %{}, "id" => "gone-1"}
      stored = %{on_receive: [unknown]}

      assert {:ok, _} = check(%{"on_send" => [unknown]}, stored)

      assert [m] =
               messages(
                 check(%{"on_receive" => [Map.put(unknown, "settings", %{"a" => 1})]}, stored)
               )

      assert m =~ "is not installed"
    end

    test "an import keeps a step of a plugin that is not installed" do
      unknown = %{"plugin" => "gone", "settings" => %{}}
      assert {:ok, _} = SectionsCheck.check(%{"on_receive" => [unknown]}, %{}, import?: true)
    end
  end
end
