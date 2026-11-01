defmodule AlterneraProxy.Plugins.Script.JsonPathSeekTest do
  @moduledoc """
  `JsonPathSeek`: where the array a path of object keys names begins, in a
  body fed in pieces cut anywhere; `:absent` when the path is not there.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Script.JsonPathSeek

  # The offset of the array's `[` in the whole body, fed in two pieces cut
  # at `cut`.
  defp seek(body, path, cut) do
    first = binary_part(body, 0, cut)
    second = binary_part(body, cut, byte_size(body) - cut)

    case JsonPathSeek.feed(JsonPathSeek.new(path), first) do
      {:found, at} ->
        {:found, at}

      :absent ->
        :absent

      {:more, seek} ->
        case JsonPathSeek.feed(seek, second) do
          {:found, at} -> {:found, cut + at}
          {:more, _seek} -> :more
          :absent -> :absent
        end
    end
  end

  defp everywhere(body, path) do
    results = for cut <- 0..byte_size(body), uniq: true, do: seek(body, path, cut)
    assert [result] = results, inspect(results)
    result
  end

  test "finds the array past other keys, strings with brackets and escapes included" do
    body = ~s({"a":"x}\\"[","b":{"customers":[1]},"n":[1,{"c":2}], "customers" : [ {"id":1} ]})
    {:found, at} = everywhere(body, ["customers"])
    assert binary_part(body, at, 3) == "[ {"
  end

  test "follows a deeper path and compares keys decoded" do
    body = ~s({"d\\u0061ta":{"items":[]}})
    {:found, at} = everywhere(body, ["data", "items"])
    assert binary_part(body, at, 2) == "[]"
  end

  test "absent: a missing key, a value on the way that is no object, a target that is no array" do
    assert everywhere(~s({"a":[1]}), ["customers"]) == :absent
    assert everywhere(~s({"data":[{"items":[]}]}), ["data", "items"]) == :absent
    assert everywhere(~s({"customers":{"a":[]}}), ["customers"]) == :absent
    assert everywhere(~s([{"customers":[]}]), ["customers"]) == :absent
    assert everywhere("text", ["customers"]) == :absent
  end

  test "a body that ends before the array is still looking" do
    assert everywhere(~s({"customers"), ["customers"]) == :more
  end
end
