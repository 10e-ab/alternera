defmodule AlterneraProxy.Pipelines.ApiDefinitions.SchemaInferenceTest do
  @moduledoc """
  A JSON Schema inferred from sample values: types, properties, required
  and items, merged over the samples, and never a value.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.SchemaInference

  test "merges objects: required holds what every sample has, types join" do
    schema =
      SchemaInference.infer([
        %{"id" => 1, "name" => "a", "tags" => ["x"]},
        %{"id" => 2.5, "name" => nil, "tags" => [], "extra" => true}
      ])

    assert schema == %{
             "type" => "object",
             "properties" => %{
               "id" => %{"type" => "number"},
               "name" => %{"type" => ["string", "null"]},
               "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
               "extra" => %{"type" => "boolean"}
             },
             "required" => ["id", "name", "tags"]
           }
  end

  test "array items merge over every element; an empty array has no items" do
    assert SchemaInference.infer([[%{"a" => 1}, %{"a" => 2, "b" => "x"}]]) == %{
             "type" => "array",
             "items" => %{
               "type" => "object",
               "properties" => %{"a" => %{"type" => "integer"}, "b" => %{"type" => "string"}},
               "required" => ["a"]
             }
           }

    assert SchemaInference.infer([[]]) == %{"type" => "array"}
  end

  test "a masked value says nothing of its type" do
    assert SchemaInference.infer([%{"card" => "masked:0123abcd"}]) == %{
             "type" => "object",
             "properties" => %{"card" => %{}},
             "required" => ["card"]
           }

    assert SchemaInference.infer([%{"n" => "masked:0123abcd"}, %{"n" => 3}]) ==
             %{
               "type" => "object",
               "properties" => %{"n" => %{"type" => "integer"}},
               "required" => ["n"]
             }
  end

  test "no value, enum, const, pattern or format is ever written" do
    schema =
      SchemaInference.infer([
        %{"email" => "a@example.com", "when" => "2026-01-01T00:00:00Z", "kind" => "x"},
        %{"email" => "b@example.com", "when" => "2026-01-02T00:00:00Z", "kind" => "x"}
      ])

    text = Jason.encode!(schema)

    for word <- ~w(enum const examples default pattern format example.com 2026 "x") do
      refute text =~ word
    end
  end
end
