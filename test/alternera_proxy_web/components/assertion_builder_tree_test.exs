defmodule AlterneraProxyWeb.Components.AssertionBuilder.TreeTest do
  @moduledoc """
  The assertion builder's tree changes (`AssertionBuilder.Tree`): paths as
  the builder encodes them, adding, removing and changing assertions and
  groups at a path, and values parsed as the test editor parses them.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Components.AssertionBuilder.Tree

  defp assertion(type, value),
    do: %{"id" => type, "type" => type, "operator" => "equals", "value" => value}

  defp tree do
    %{
      "combinator" => "and",
      "enabled" => true,
      "assertions" => [assertion("status_code", 200)],
      "groups" => [
        %{
          "combinator" => "or",
          "assertions" => [assertion("request_method", "GET")],
          "groups" => [%{"assertions" => [assertion("request_url", "http://a/")], "groups" => []}]
        }
      ]
    }
  end

  describe "paths" do
    test "an encoded field name gives its path, index and value" do
      assert Tree.field(
               %{"assertion_type__0" => "status_code", "_target" => ["x"]},
               "assertion_type_"
             ) ==
               {:ok, "", 0, "status_code"}

      assert Tree.field(
               %{"assertion_operator_groups.0.groups.1_3" => "contains"},
               "assertion_operator_"
             ) ==
               {:ok, "groups.0.groups.1", 3, "contains"}

      assert Tree.field(%{"other" => "x"}, "assertion_type_") == :error
      assert Tree.field(%{"assertion_type__x" => "x"}, "assertion_type_") == :error
    end

    test "get and put reach nested groups; a path to nothing changes nothing" do
      assert Tree.get(tree(), "") == tree()
      assert [%{"type" => "request_url"}] = Tree.get(tree(), "groups.0.groups.0")["assertions"]
      assert Tree.get(tree(), "groups.5") == %{}

      put = Tree.put(tree(), "groups.0.groups.0", %{"assertions" => [], "groups" => []})
      assert Tree.get(put, "groups.0.groups.0")["assertions"] == []
      assert Tree.put(tree(), "groups.9", %{}) == tree()
    end

    test "parent of a group path" do
      assert Tree.parent("groups.0.groups.2") == {"groups.0", 2}
      assert Tree.parent("groups.1") == {"", 1}
      assert Tree.parent("") == nil
    end
  end

  describe "assertions" do
    test "add one to a group, completing a bare group" do
      tree = Tree.add_assertion(tree(), "groups.0.groups.0", Tree.new_assertion("status_code"))
      group = Tree.get(tree, "groups.0.groups.0")

      assert [%{"type" => "request_url"}, %{"type" => "status_code", "value" => "200"}] =
               group["assertions"]

      assert %{"combinator" => "and", "not" => false, "enabled" => true} = group
    end

    test "remove one, and an index past the end changes nothing" do
      assert Tree.remove_assertion(tree(), "", 0)["assertions"] == []
      assert Tree.update_assertion(tree(), "", 4, fn _ -> :never end) == tree()
    end

    test "a type change resets the operator, value and name" do
      tree =
        tree()
        |> Tree.set_field("", 0, "header_name", "x-a")
        |> Tree.set_type("", 0, "request_query")

      assert [
               %{
                 "type" => "request_query",
                 "operator" => "equals",
                 "value" => "",
                 "param_name" => ""
               } = changed
             ] =
               tree["assertions"]

      refute Map.has_key?(changed, "header_name")
    end

    test "JSONPath equals keeps the value aside, and leaving it brings it back" do
      tree = Tree.set_operator(tree(), "groups.0", 0, "json_path_equals")

      assert [%{"value" => "", "path" => "", "_value_backup" => "GET"}] =
               Tree.get(tree, "groups.0")["assertions"]

      tree = Tree.set_operator(tree, "groups.0", 0, "equals")

      assert [%{"value" => "GET", "operator" => "equals"} = back] =
               Tree.get(tree, "groups.0")["assertions"]

      refute Map.has_key?(back, "path")
    end

    test "status values parse as numbers, ranges and lists; text that is not one is kept" do
      assert [%{"value" => 404}] = Tree.set_value(tree(), "", 0, "404")["assertions"]
      assert [%{"value" => "4x4"}] = Tree.set_value(tree(), "", 0, "4x4")["assertions"]

      one_of = Tree.set_operator(tree(), "", 0, "one_of")
      assert [%{"value" => [200, 201]}] = Tree.set_value(one_of, "", 0, "200, 201,")["assertions"]

      range = Tree.set_operator(tree(), "", 0, "in_range")

      assert [%{"value" => [200, 299]}] =
               Tree.set_value(range, "", 0, nil, %{"min" => "200", "max" => "299"})["assertions"]
    end

    test "flags toggle, a schema parses when it is JSON" do
      assert [%{"enabled" => false}] =
               Tree.toggle_assertion(tree(), "", 0, "enabled")["assertions"]

      assert [%{"normalize_json" => true}] =
               Tree.toggle_assertion(tree(), "", 0, "normalize_json")["assertions"]

      assert [%{"schema" => %{"type" => "object"}}] =
               Tree.set_schema(tree(), "", 0, ~s({"type":"object"}))["assertions"]

      assert [%{"schema" => "{nope"}] = Tree.set_schema(tree(), "", 0, "{nope")["assertions"]
    end
  end

  describe "groups" do
    test "add, toggle and remove" do
      tree = Tree.add_group(tree(), "groups.0")
      assert length(Tree.get(tree, "groups.0")["groups"]) == 2
      assert Tree.get(tree, "groups.0.groups.1") == Tree.new_group()

      assert Tree.toggle_combinator(tree, "groups.0")["groups"] |> hd() |> Map.get("combinator") ==
               "and"

      assert Tree.toggle_combinator(tree, "")["combinator"] == "or"
      assert Tree.toggle_group(tree, "groups.0", "not") |> Tree.get("groups.0") |> Map.get("not")

      refute Tree.toggle_group(tree, "groups.0", "enabled")
             |> Tree.get("groups.0")
             |> Map.get("enabled")

      tree = Tree.remove_group(tree, "groups.0.groups.0")
      assert [%{"combinator" => "and", "assertions" => []}] = Tree.get(tree, "groups.0")["groups"]
      assert Tree.remove_group(tree, "") == tree
    end
  end
end
