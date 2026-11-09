defmodule AlterneraProxy.Plugins.Map.PathSuggestionsTest do
  @moduledoc """
  `Map.PathSuggestions`: the arrays Each may name and the paths a row's
  From may read, from the JSON paths of the previewed body.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Map.PathSuggestions

  @paths [
    "$.items",
    "$.items.0",
    "$.items.0.id",
    "$.items.0.tags",
    "$.items.0.tags.0",
    "$.items.1",
    "$.items.1.id",
    "$.items.1.price",
    "$.meta",
    "$.meta.count"
  ]

  test "arrays are the paths with an element, an array in an element left out" do
    assert PathSuggestions.arrays(@paths) == ["items"]
    assert PathSuggestions.arrays(["$.0", "$.0.id"]) == ["$"]
    assert PathSuggestions.arrays(nil) == []
  end

  test "fields are relative to one element of Each's array, each once" do
    assert PathSuggestions.fields(@paths, "items") == ["id", "tags", "tags.0", "price"]
    assert PathSuggestions.fields(@paths, "$.items") == ["id", "tags", "tags.0", "price"]
    assert PathSuggestions.fields(["$.0", "$.0.id"], "$") == ["id"]
  end

  test "without Each, the paths of the body's root" do
    assert PathSuggestions.fields(["$.a", "$.a.b"], "") == ["a", "a.b"]
    assert PathSuggestions.fields(nil, nil) == []
  end
end
