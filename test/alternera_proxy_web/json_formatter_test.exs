defmodule AlterneraProxyWeb.JsonFormatterTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.JsonFormatter

  describe "prettify_json/1 preserves property order" do
    test "does not sort object keys" do
      {:ok, out} = JsonFormatter.prettify_json(~s({"zebra":1,"apple":2,"mango":3}))

      assert out == """
             {
               "zebra": 1,
               "apple": 2,
               "mango": 3
             }\
             """

      # Sanity: keys appear in the original order, not alphabetical.
      assert index_of(out, "zebra") < index_of(out, "apple")
      assert index_of(out, "apple") < index_of(out, "mango")
    end

    test "preserves order in nested objects" do
      {:ok, out} = JsonFormatter.prettify_json(~s({"outer":{"z":1,"a":2}}))
      assert index_of(out, "\"z\"") < index_of(out, "\"a\"")
    end

    test "leaves arrays in their original order" do
      assert {:ok, "[\n  3,\n  1,\n  2\n]"} = JsonFormatter.prettify_json(~s([3,1,2]))
    end

    test "returns :error for invalid JSON" do
      assert :error = JsonFormatter.prettify_json("not json")
    end
  end

  describe "prettify_json_with_nested/2 preserves property order" do
    test "keeps order without expansion" do
      {:ok, out} = JsonFormatter.prettify_json_with_nested(~s({"z":1,"a":2}), false)
      assert index_of(out, "\"z\"") < index_of(out, "\"a\"")
    end

    test "keeps order in expanded nested JSON strings" do
      content = ~s({"data":"{\\"zoo\\":1,\\"aardvark\\":2}"})
      {:ok, out} = JsonFormatter.prettify_json_with_nested(content, true)

      assert index_of(out, "zoo") < index_of(out, "aardvark")
    end
  end

  defp index_of(string, needle) do
    {start, _len} = :binary.match(string, needle)
    start
  end
end
