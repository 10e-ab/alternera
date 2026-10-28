defmodule AlterneraProxyWeb.EditingPostedFieldsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.EditingPostedFields

  @posted %{"name" => "N", "description" => "stale", "priority" => "5"}

  test "a change event takes only the field its _target names, all without one" do
    assert EditingPostedFields.take(@posted, :change, target: ["test", "name"]) == %{
             "name" => "N"
           }

    assert EditingPostedFields.take(@posted, :change, target: nil) == @posted
  end

  test "a Save drops the fields another client set, unless the focus is there" do
    stale = MapSet.new(["description"])

    assert EditingPostedFields.take(@posted, :save, stale: stale, focus: {"meta", "name"}) ==
             %{"name" => "N", "priority" => "5"}

    assert EditingPostedFields.take(@posted, :save, stale: stale, focus: {"meta", "description"}) ==
             @posted

    assert EditingPostedFields.take(@posted, :save, stale: nil, focus: nil) == @posted
  end

  test "a value change is pushed only for text and numbers that changed" do
    assert [%{node: "meta", field: "f", input: 0, from: "", to: "1"}] =
             EditingPostedFields.change("meta", "f", 0, nil, 1)

    assert EditingPostedFields.change("meta", "f", 0, "a", "a") == []
    assert EditingPostedFields.change("meta", "f", 0, %{}, "a") == []
  end

  test "conditions are pushed by their inputs' DOM ids, keyed as the page shows them" do
    before = %{"conditions" => [%{"_eid" => "cond-1", "type" => "path", "pattern" => "/a"}]}
    after_ops = %{"conditions" => [%{"_eid" => "cond-1", "type" => "path", "pattern" => "/b"}]}
    key_of = EditingPostedFields.keys_by_eid(%{"item_3" => %{"_eid" => "cond-1"}})
    ops = [%{"type" => "set_condition", "id" => "cond-1", "field" => "pattern", "value" => "/b"}]

    assert [%{id: "condition-item_3-pattern", from: "/a", to: "/b"}] =
             EditingPostedFields.condition_values(before, after_ops, ops, key_of, "condition-")
  end
end
