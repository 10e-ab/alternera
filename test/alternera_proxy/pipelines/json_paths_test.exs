defmodule AlterneraProxy.Pipelines.JsonPathsTest do
  @moduledoc """
  The JSON paths the pipeline editor offers as completions for a transform
  step's JSON field: every key and index, parents first, in document order,
  in the `$.` form the JSON actions take; capped; none for a body that is
  not JSON.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.JsonPaths

  test "objects and arrays, parents before children, in document order" do
    body = ~s({"user": {"name": "Ada", "tags": ["a", {"x": 1}]}, "ok": true})

    assert JsonPaths.paths(body) == [
             "$.user",
             "$.user.name",
             "$.user.tags",
             "$.user.tags.0",
             "$.user.tags.1",
             "$.user.tags.1.x",
             "$.ok"
           ]
  end

  test "a top-level array and the cap" do
    assert JsonPaths.paths(~s([{"a": 1}, 2])) == ["$.0", "$.0.a", "$.1"]
    assert length(JsonPaths.paths(~s({"a": 1, "b": 2, "c": 3}), 2)) == 2
  end

  test "no paths for a body that is not a JSON object or array" do
    assert JsonPaths.paths("not json") == []
    assert JsonPaths.paths(~s("just a string")) == []
    assert JsonPaths.paths(nil) == []
  end
end
