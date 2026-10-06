defmodule ReactiveProxy.Plugins.JsonPathTest do
  @moduledoc "The paths and literals the Transform and Map plugins share."
  use ExUnit.Case, async: true

  alias Jason.OrderedObject
  alias ReactiveProxy.Plugins.JsonPath

  doctest JsonPath

  test "segments/1 splits a dot path; $ and blank name the root" do
    assert JsonPath.segments("user.address.city") == ["user", "address", "city"]
    assert JsonPath.segments(" $.items.0 ") == ["items", "0"]
    assert JsonPath.segments("$") == []
    assert JsonPath.segments("") == []
    assert JsonPath.segments(nil) == []
  end

  test "literal/1 reads JSON, and takes text that is not JSON as a string" do
    assert JsonPath.literal("42") == 42
    assert JsonPath.literal(~s("42")) == "42"
    assert JsonPath.literal(~s({"b": 1, "a": 2})) == %OrderedObject{values: [{"b", 1}, {"a", 2}]}
    assert JsonPath.literal("not json") == "not json"
    assert JsonPath.literal(nil) == nil
    assert JsonPath.literal(7) == 7
  end

  test "fetch/2 walks objects and array indexes" do
    {:ok, json} = JsonPath.decode(~s({"a": {"b": [10, {"c": null}]}, "a": 0}))

    assert JsonPath.fetch(json, ["a", "b", "0"]) == {:ok, 10}
    assert JsonPath.fetch(json, ["a", "b", "1", "c"]) == {:ok, nil}
    assert JsonPath.fetch(json, ["a", "b", "2"]) == :error
    assert JsonPath.fetch(json, ["a", "x"]) == :error
    assert JsonPath.fetch(json, ["a", "b", "0", "deeper"]) == :error
    assert JsonPath.fetch(json, []) == {:ok, json}
  end
end
