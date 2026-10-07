defmodule ReactiveProxy.Pipelines.SectionsCheckTest do
  @moduledoc """
  `Pipelines.SectionsCheck`: what a write of a pipeline's sections must
  hold, at every depth of every section, and the messages that name the
  section and the node (`"<section> step <id>: …"`).
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.SectionsCheck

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
    assert {:ok, %{"on_request" => [step], "on_response" => []}} =
             check(%{"on_request" => [@header], "on_response" => []})

    assert step["id"] == "rewrite-1"
  end

  test "ids are unique across sections and depths" do
    a = Map.put(@header, "id", "same")

    assert [
             "on_response step on_response/0: id \"same\" is already used by on_request step on_request/0"
           ] =
             messages(check(%{"on_request" => [a], "on_response" => [a]}))

    nested = choice([branch([method_is("GET")], [a])], %{"id" => "c"})
    assert [message] = messages(check(%{"on_request" => [a, nested]}))
    assert message =~ "already used"
  end

  test "the stored sections a write does not change count for uniqueness" do
    stored = %{on_response: [Map.put(@header, "id", "taken")]}

    assert {:error, [{:on_request, message}]} =
             SectionsCheck.check(%{"on_request" => [Map.put(@header, "id", "taken")]}, stored,
               unchanged: stored
             )

    assert message =~ "already used"
  end

  test "Configuration only in On request" do
    config = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}
    assert {:ok, _} = check(%{"on_request" => [config]})
    assert [message] = messages(check(%{"on_response" => [config]}))

    assert message =~
             "on_response step on_response/0: a Configuration step runs in On request only"
  end

  test "on_error is continue (or fail, the default); timeout_ms is 1..600000" do
    assert {:ok, %{"on_request" => [step]}} =
             check(%{"on_request" => [Map.put(@header, "on_error", "continue")]})

    assert step["on_error"] == "continue"

    assert {:ok, %{"on_request" => [step]}} =
             check(%{"on_request" => [Map.put(@header, "on_error", "fail")]})

    refute Map.has_key?(step, "on_error")

    assert [message] = messages(check(%{"on_request" => [Map.put(@header, "on_error", "retry")]}))
    assert message =~ "on_error must be"

    assert {:ok, _} = check(%{"on_request" => [Map.put(@header, "timeout_ms", 600_000)]})
    assert [message] = messages(check(%{"on_request" => [Map.put(@header, "timeout_ms", 0)]}))
    assert message =~ "timeout_ms"
    assert [_] = messages(check(%{"on_request" => [Map.put(@header, "timeout_ms", 600_001)]}))
  end

  test "a stored direction is refused: the section is the phase" do
    step = put_in(@header, ["settings", "direction"], "request")
    assert [message] = messages(check(%{"on_request" => [step]}))
    assert message =~ "settings take no direction"
  end

  test "a plugin's own refusal names the node" do
    bad = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "nope"}]},
      "id" => "broken"
    }

    assert [message] = messages(check(%{"on_request" => [bad]}))
    assert message =~ "on_request step broken:"
  end

  test "Rewrite in On response is checked as a response step" do
    path_rewrite = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "path", "action" => "rewrite", "value" => "/x"}]}
    }

    assert {:ok, _} = check(%{"on_request" => [path_rewrite]})
    assert [_] = messages(check(%{"on_response" => [path_rewrite]}))
  end

  describe "containers" do
    test "a valid choice and try" do
      sections = %{
        "on_request" => [
          choice([branch([method_is("GET")], [@header])], %{"otherwise" => [@header]}),
          try_node([@header], [
            %{"errors" => ["timeout", "*"], "steps" => [], "then" => "propagate"}
          ])
        ]
      }

      assert {:ok, %{"on_request" => [choice, try_node]}} = check(sections)
      assert choice["id"] == "choice-1"
      assert try_node["id"] == "try-1"
    end

    test "a choice needs a branch, a branch a condition" do
      assert [m] = messages(check(%{"on_request" => [choice([])]}))
      assert m =~ "at least one branch"

      assert [m] = messages(check(%{"on_request" => [choice([branch([])])]}))
      assert m =~ "at least one condition"
    end

    test "a try needs a catch; a catch a then of continue or propagate; error types are slugs" do
      assert [m] = messages(check(%{"on_request" => [try_node([], [])]}))
      assert m =~ "at least one catch"

      assert [m] = messages(check(%{"on_request" => [try_node([], [%{"steps" => []}])]}))
      assert m =~ ~s(then must be "continue" or "propagate")

      assert [m] =
               messages(
                 check(%{
                   "on_request" => [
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
                   "on_request" => [
                     choice([branch([method_is("GET")])], %{"on_error" => "continue"})
                   ]
                 })
               )

      assert m =~ "on_error is not part of this node"

      assert [m] =
               messages(
                 check(%{
                   "on_request" => [
                     try_node([], [%{"steps" => [], "then" => "continue", "x" => 1}])
                   ]
                 })
               )

      assert m =~ "x is not part of this node"
    end

    test "an unknown node type is refused" do
      assert [m] = messages(check(%{"on_request" => [%{"type" => "parallel"}]}))
      assert m =~ "unknown node type"
    end

    test "steps inside containers are checked like any other" do
      bad = put_in(@header, ["settings", "direction"], "request")

      assert [m] =
               messages(check(%{"on_request" => [choice([branch([method_is("GET")], [bad])])]}))

      assert m =~ "on_request step on_request/0/branch:0/0: settings take no direction"
    end
  end

  describe "branch and catch conditions" do
    test "body conditions are refused" do
      body = %{"type" => "request_body", "operator" => "contains", "value" => "x"}
      assert [m] = messages(check(%{"on_request" => [choice([branch([body])])]}))
      assert m =~ "cannot be decided on a body"
    end

    test "an unknown type is refused" do
      assert [m] =
               messages(check(%{"on_request" => [choice([branch([%{"type" => "moon_phase"}])])]}))

      assert m =~ "unknown condition type"
    end

    test "var and error conditions are accepted anywhere" do
      var = %{"type" => "var", "name" => "kind", "operator" => "equals", "value" => "a"}
      error = %{"type" => "error", "name" => "type", "operator" => "equals", "value" => "timeout"}
      assert {:ok, _} = check(%{"on_request" => [choice([branch([var, error])])]})
    end

    test "a var condition needs a name and a known operator" do
      assert [m] =
               messages(
                 check(%{
                   "on_request" => [
                     choice([branch([%{"type" => "var", "operator" => "equals"}])])
                   ]
                 })
               )

      assert m =~ "variable name"

      assert [m] =
               messages(
                 check(%{
                   "on_request" => [
                     choice([branch([%{"type" => "var", "name" => "x", "operator" => "gt"}])])
                   ]
                 })
               )

      assert m =~ "operator"
    end

    test "response_status only in On response and On error" do
      status = %{"type" => "response_status", "operator" => "class", "value" => "5xx"}
      assert {:ok, _} = check(%{"on_response" => [choice([branch([status])])]})
      assert {:ok, _} = check(%{"on_error" => [choice([branch([status])])]})
      assert [m] = messages(check(%{"on_request" => [choice([branch([status])])]}))
      assert m =~ "cannot be used in On request"
    end

    test "catch conditions are checked too" do
      body = %{"type" => "request_body_json", "json_path" => "$.a"}

      assert [_] =
               messages(
                 check(%{
                   "on_request" => [
                     try_node([], [%{"when" => [body], "steps" => [], "then" => "continue"}])
                   ]
                 })
               )
    end
  end

  describe "exemptions for stored steps" do
    test "a stored step of a plugin that is not installed may stay, anywhere it moves" do
      unknown = %{"plugin" => "gone", "settings" => %{}, "id" => "gone-1"}
      stored = %{on_request: [unknown]}

      assert {:ok, _} = check(%{"on_response" => [unknown]}, stored)

      assert [m] =
               messages(
                 check(%{"on_request" => [Map.put(unknown, "settings", %{"a" => 1})]}, stored)
               )

      assert m =~ "is not installed"
    end

    test "an import keeps a step of a plugin that is not installed" do
      unknown = %{"plugin" => "gone", "settings" => %{}}
      assert {:ok, _} = SectionsCheck.check(%{"on_request" => [unknown]}, %{}, import?: true)
    end
  end
end
