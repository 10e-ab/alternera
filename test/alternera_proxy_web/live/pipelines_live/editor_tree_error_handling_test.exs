defmodule AlterneraProxyWeb.PipelinesLive.EditorTreeErrorHandlingTest do
  @moduledoc """
  `EditorTree.error_handling_keys/1`: the nodes that run while an error is
  handled, where a template field may read `${error.<field>}`. Every node of
  On error and of a Try's catches, at any depth; a Try's own steps only
  inside one of those; never the steps of an inline For each, which run as
  a pipeline of their own.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  defp step(key), do: %{kind: :step, key: key}

  defp try_node(key, body, catch_steps),
    do: %{kind: :try, key: key, steps: body, catches: [%{key: key <> "-c", steps: catch_steps}]}

  defp each(key, steps),
    do: %{
      kind: :step,
      key: key,
      plugin: "for_each",
      settings: %{"inline" => true},
      steps: steps
    }

  test "On error's nodes handle an error, the flow's do not" do
    keys =
      EditorTree.error_handling_keys(%{
        "before" => [step("b1")],
        "on_error" => [step("e1"), %{kind: :cache, key: "e2", steps: [step("e3")]}]
      })

    assert keys == MapSet.new(["e1", "e2", "e3"])
  end

  test "a Try's catch handles an error, its body does not" do
    keys =
      EditorTree.error_handling_keys(%{
        "before" => [
          try_node("t", [step("body")], [step("caught"), try_node("t2", [step("inner")], [])])
        ]
      })

    assert MapSet.member?(keys, "caught")
    refute MapSet.member?(keys, "body")
    refute MapSet.member?(keys, "t")
    # A Try inside a catch: its own body still runs while the outer error is handled.
    assert MapSet.member?(keys, "t2")
    assert MapSet.member?(keys, "inner")
  end

  test "a Try's body inside On error handles the error" do
    keys = EditorTree.error_handling_keys(%{"on_error" => [try_node("t", [step("body")], [])]})
    assert MapSet.member?(keys, "body")
  end

  test "an inline For each's steps run without the error" do
    keys = EditorTree.error_handling_keys(%{"on_error" => [each("loop", [step("inside")])]})

    assert MapSet.member?(keys, "loop")
    refute MapSet.member?(keys, "inside")
  end

  describe "FlowEditing.with_error_hints/3" do
    alias AlterneraProxyWeb.PipelinesLive.FlowEditing

    @pipeline %{
      before: [%{"id" => "deny", "plugin" => "fail", "settings" => %{}}],
      implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
      on_error: [%{"id" => "handler", "plugin" => "respond", "settings" => %{}}]
    }

    test "adds the error's fields for a step in On error only" do
      assert %{input: [], error: [{"type", nil} | _]} =
               FlowEditing.with_error_hints(%{input: []}, @pipeline, "handler")

      assert FlowEditing.with_error_hints(%{input: []}, @pipeline, "deny") == %{input: []}
      assert FlowEditing.with_error_hints(%{}, nil, "handler") == %{}
      assert FlowEditing.with_error_hints(%{}, @pipeline, nil) == %{}
    end
  end
end
