defmodule ReactiveProxy.RoutingRules.ConditionNegateFormTest do
  @moduledoc """
  `Condition.changeset/2` validates but never writes: what reaches the two
  matchers is the raw stored map, and `RoutingRuleMatcher.negated?/1` reads
  only `true` and `"true"`. Ecto's boolean cast is wider, so `"negate": "1"`
  validated and then matched the OPPOSITE of what its author asked for, with
  nothing to show for it.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.RoutingRuleMatcher
  alias ReactiveProxy.RoutingRules.Condition

  defp valid?(attrs), do: Condition.changeset(%Condition{}, attrs).valid?

  test "the forms the matchers read are accepted" do
    for negate <- [true, false, "true", "false"] do
      assert valid?(%{"type" => "path", "value" => "/x", "negate" => negate}),
             "expected #{inspect(negate)} to be accepted"
    end

    assert valid?(%{"type" => "path", "value" => "/x"})
  end

  test "a form the matchers do not read is refused rather than stored and ignored" do
    changeset = Condition.changeset(%Condition{}, %{"type" => "path", "negate" => "1"})

    refute changeset.valid?
    assert Keyword.has_key?(changeset.errors, :negate)

    # The reason it must be refused: both engines share this predicate.
    refute RoutingRuleMatcher.negated?(%{"negate" => "1"})
  end

  test "a non-object condition is an error, not a raise" do
    alias ReactiveProxy.RoutingRules.Changes.ValidateConditions

    changeset =
      ReactiveProxy.RoutingRules.RoutingRule
      |> Ash.Changeset.new()
      |> Ash.Changeset.force_change_attribute(:conditions, ["not an object"])
      |> ValidateConditions.change([], %{})

    refute changeset.valid?
  end
end
