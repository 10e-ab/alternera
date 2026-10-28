defmodule AlterneraProxy.Editing.FieldsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Editing.Fields

  test "names the field each field operation sets" do
    assert Fields.keys_of(%{"type" => "set_node", "id" => "s1", "field" => "description"}) ==
             [{"s1", "description"}]

    assert Fields.keys_of(%{"type" => "set_settings", "id" => "s1", "settings" => %{}}) ==
             [{"s1", "settings"}]

    assert Fields.keys_of(%{
             "type" => "set_branch",
             "id" => "choice-1",
             "branch" => "b-1",
             "field" => "description"
           }) == [{"b-1", "description"}]

    assert Fields.keys_of(%{
             "type" => "set_catch",
             "id" => "try-1",
             "catch" => "c-1",
             "field" => "errors"
           }) == [{"c-1", "errors"}]

    # A cache's setting, one field each.
    assert Fields.keys_of(%{
             "type" => "set_cache",
             "id" => "rates-cache",
             "field" => "ttl",
             "value" => 300
           }) == [{"rates-cache", "ttl"}]

    # A condition row is one field, whichever of its fields changed.
    assert Fields.keys_of(%{"type" => "set_condition", "id" => "cond-1", "field" => "value"}) ==
             [{"cond-1", "condition"}]

    assert Fields.keys_of(%{"type" => "replace_condition", "id" => "cond-1", "condition" => %{}}) ==
             [{"cond-1", "condition"}]

    assert Fields.keys_of(%{"type" => "set_meta", "field" => "host_pattern"}) ==
             [{"meta", "host_pattern"}]

    assert Fields.keys_of(%{"type" => "set_label", "key" => "team"}) == [{"labels", "team"}]
  end

  test "structural operations set no field" do
    for type <-
          ~w(insert_node remove_node move_node add_branch remove_branch add_otherwise
             remove_otherwise add_catch remove_catch add_condition remove_condition
             remove_label set_linked_exchange) do
      assert Fields.keys_of(%{"type" => type, "id" => "s1"}) == [], type
    end

    assert Fields.keys_of(%{"type" => "set_node"}) == []
    assert Fields.keys_of(%{}) == []
  end
end
