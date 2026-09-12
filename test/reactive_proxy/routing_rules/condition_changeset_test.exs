defmodule ReactiveProxy.RoutingRules.ConditionChangesetTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.Condition

  defp build(attrs), do: Condition.changeset(%Condition{}, attrs)

  test "negate is accepted" do
    cs = build(%{"type" => "path", "pattern" => "/x", "negate" => true})
    assert cs.valid?
  end

  test "case_sensitive: true is refused because no matcher reads it" do
    cs = build(%{"type" => "path", "pattern" => "/x", "case_sensitive" => true})
    refute cs.valid?

    assert {:case_sensitive, {message, _}} =
             Enum.find(cs.errors, &(elem(&1, 0) == :case_sensitive))

    assert message =~ "not supported"
  end

  test "case_sensitive: false is accepted" do
    cs = build(%{"type" => "path", "pattern" => "/x", "case_sensitive" => false})
    assert cs.valid?
  end
end
