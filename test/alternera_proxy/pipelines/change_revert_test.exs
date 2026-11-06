defmodule AlterneraProxy.Pipelines.ChangeRevertTest do
  @moduledoc """
  `ChangeRevert.revert/3` on pipelines built in memory: each kind of change
  put back as the older revision has it, the others left as they are.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ChangeRevert

  defp step(id, value), do: %{"id" => id, "plugin" => "rewrite", "settings" => %{"v" => value}}

  defp try_step(id, steps, extra \\ %{}),
    do: Map.merge(%{"id" => id, "type" => "try", "steps" => steps, "catches" => []}, extra)

  defp pipeline(attrs) do
    Map.merge(
      %{
        name: "p",
        host_pattern: "shop.example.com",
        private: false,
        conditions: [],
        priority: 100,
        deadline_ms: nil,
        before: [],
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
        after: [],
        on_error: []
      },
      attrs
    )
  end

  test "an added step is dropped and a changed one gets its old settings" do
    old = pipeline(%{before: [step("a", 1), step("b", 1)]})
    new = pipeline(%{before: [step("a", 2), step("new", 1), step("b", 2)]})

    assert {:ok, attrs} = ChangeRevert.revert(old, new, ["step:new", "step:a"])
    assert attrs.before == [step("a", 1), step("b", 2)]
  end

  test "a changed container gets its own fields back and keeps its inner steps" do
    old = pipeline(%{before: [try_step("t", [step("in", 1)], %{"description" => "old"})]})
    new = pipeline(%{before: [try_step("t", [step("in", 2)], %{"description" => "new"})]})

    assert {:ok, %{before: [container]}} = ChangeRevert.revert(old, new, ["step:t"])
    assert container["description"] == "old"
    assert container["steps"] == [step("in", 2)]

    assert {:ok, %{before: [inner_reverted]}} = ChangeRevert.revert(old, new, ["step:in"])
    assert inner_reverted["steps"] == [step("in", 1)]
    assert inner_reverted["description"] == "new"
  end

  test "a container whose lanes changed in number keeps its lanes as they are" do
    catch_ = fn steps -> %{"then" => "continue", "errors" => ["*"], "steps" => steps} end

    old = pipeline(%{before: [try_step("t", [step("in", 1)], %{"catches" => [catch_.([])]})]})

    new_catches = [catch_.([step("c1", 1)]), catch_.([step("c2", 1)])]

    new =
      pipeline(%{
        before: [
          try_step("t", [step("in", 1)], %{"catches" => new_catches, "description" => "new"})
        ]
      })

    assert {:ok, %{before: [container]}} = ChangeRevert.revert(old, new, ["step:t"])
    refute Map.has_key?(container, "description")
    assert container["catches"] == new_catches
  end

  test "a removed step goes back after the step before it, nested too" do
    old =
      pipeline(%{
        before: [step("a", 1), step("gone", 1), step("b", 1)],
        implementation: [try_step("t", [step("x", 1), step("inner-gone", 1)])]
      })

    new =
      pipeline(%{
        before: [step("new", 1), step("a", 1), step("b", 1)],
        implementation: [try_step("t", [step("x", 1)])]
      })

    assert {:ok, attrs} = ChangeRevert.revert(old, new, ["removed:gone", "removed:inner-gone"])
    assert Enum.map(attrs.before, & &1["id"]) == ["new", "a", "gone", "b"]
    assert [%{"steps" => [%{"id" => "x"}, %{"id" => "inner-gone"}]}] = attrs.implementation
  end

  test "settings, host and private go back; an unknown change is refused" do
    old = pipeline(%{priority: 100, host_pattern: "a.example.com"})
    new = pipeline(%{priority: 5, host_pattern: "b.example.com", private: true})

    assert {:ok, attrs} =
             ChangeRevert.revert(old, new, ["setting:priority", "host", "private"])

    assert {attrs.priority, attrs.host_pattern, attrs.private} == {100, "a.example.com", false}

    assert {:error, {:unknown_change, "setting:nope"}} =
             ChangeRevert.revert(old, new, ["setting:nope"])

    assert {:error, {:unknown_change, "step:missing"}} =
             ChangeRevert.revert(old, new, ["step:missing"])
  end
end
