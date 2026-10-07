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

  test "put/3 sets in place, appends new keys, makes objects on the way, refuses scalars" do
    {:ok, json} = JsonPath.decode(~s({"a":{"b":1},"z":null,"list":[1,2]}))

    assert {:ok, set} = JsonPath.put(json, ["a", "b"], 2)
    assert Jason.encode!(set) == ~s({"a":{"b":2},"z":null,"list":[1,2]})

    assert {:ok, set} = JsonPath.put(json, ["z", "y"], true)
    assert Jason.encode!(set) == ~s({"a":{"b":1},"z":{"y":true},"list":[1,2]})

    assert {:ok, set} = JsonPath.put(json, ["new", "deep"], "x")
    assert Jason.encode!(set) == ~s({"a":{"b":1},"z":null,"list":[1,2],"new":{"deep":"x"}})

    assert {:ok, set} = JsonPath.put(json, ["list", "1"], 9)
    assert Jason.encode!(set) == ~s({"a":{"b":1},"z":null,"list":[1,9]})

    assert JsonPath.put(json, [], 1) == {:error, "no field"}
    assert JsonPath.put(json, ["list", "5"], 1) == {:error, "no array element 5"}

    assert JsonPath.put(json, ["a", "b", "c"], 1) ==
             {:error, "c is not inside an object or array"}
  end
end
