defmodule AlterneraProxy.Pipelines.SchemaRegistry.FieldsTest do
  @moduledoc """
  The fields a schema declares, for the `${input.<name>.<field>}`
  suggestions (`SchemaRegistry.Fields.of/2`): properties and nested
  objects, through `allOf`, local and registry references, bounded and
  cycle-safe.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.SchemaRegistry.Fields

  defp none(_name), do: :error

  test "properties, sorted, and an object's properties below them with their types" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "total" => %{"type" => "number"},
        "customer" => %{
          "type" => "object",
          "properties" => %{"email" => %{"type" => "string"}}
        },
        "tags" => %{"type" => "array", "items" => %{"properties" => %{"x" => %{}}}},
        "not a segment" => %{"type" => "string"}
      }
    }

    assert Fields.of(schema, &none/1) == [
             {"customer", "object"},
             {"customer.email", "string"},
             {"tags", "array"},
             {"total", "number"}
           ]
  end

  test "follows allOf, local $defs and registry names, asking for a version as written" do
    lookup = fn
      "common/Address@^1.0" -> {:ok, %{"properties" => %{"city" => %{"type" => "string"}}}}
      "common/Address" -> {:ok, %{"properties" => %{"draft_only" => %{"type" => "string"}}}}
      _name -> :error
    end

    schema = %{
      "$defs" => %{"Id" => %{"properties" => %{"value" => %{"type" => ["string", "null"]}}}},
      "allOf" => [%{"properties" => %{"id" => %{"$ref" => "#/$defs/Id"}}}],
      "properties" => %{
        "ship_to" => %{"$ref" => "registry:common/Address@^1.0"},
        "lost" => %{"$ref" => "registry:common/Missing"}
      }
    }

    assert Fields.of(schema, lookup) == [
             {"lost", nil},
             {"ship_to", "object"},
             {"ship_to.city", "string"},
             {"id", "object"},
             {"id.value", "string or null"}
           ]
  end

  test "properties written beside a $ref count with those it stands for" do
    lookup = fn
      "common/Base" -> {:ok, %{"properties" => %{"id" => %{"type" => "string"}}}}
      _name -> :error
    end

    schema = %{
      "properties" => %{
        "order" => %{
          "$ref" => "registry:common/Base",
          "properties" => %{"note" => %{"type" => "string"}}
        }
      }
    }

    assert Fields.of(schema, lookup) == [
             {"order", "object"},
             {"order.id", "string"},
             {"order.note", "string"}
           ]
  end

  test "a cycle ends, and so does depth" do
    node = %{"properties" => %{"next" => %{"$ref" => "#/$defs/Node"}}}
    schema = %{"$defs" => %{"Node" => node}, "$ref" => "#/$defs/Node"}

    paths = schema |> Fields.of(&none/1) |> Enum.map(&elem(&1, 0))
    assert paths == ["next"]

    deep =
      Enum.reduce(1..10, %{"type" => "string"}, fn _level, inner ->
        %{"properties" => %{"a" => inner}}
      end)

    assert deep |> Fields.of(&none/1) |> Enum.map(&elem(&1, 0)) ==
             ["a", "a.a", "a.a.a", "a.a.a.a"]
  end

  test "a schema whose references fan out stops at its budget, each name read once" do
    test = self()

    # Each level's allOf names the next level ten times: 10^30 walks
    # without a budget, none of them a level deeper.
    lookup = fn "fan/L" <> n = name ->
      send(test, {:read, name})
      level = String.to_integer(n)

      body =
        if level == 30,
          do: %{"properties" => %{"leaf" => %{"type" => "string"}}},
          else: %{"allOf" => List.duplicate(%{"$ref" => "registry:fan/L#{level + 1}"}, 10)}

      {:ok, body}
    end

    {micros, fields} =
      :timer.tc(fn -> Fields.of(%{"$ref" => "registry:fan/L0"}, lookup) end)

    assert fields == [{"leaf", "string"}]
    assert micros < 2_000_000

    reads = for _ <- 0..30, do: receive(do: ({:read, name} -> name), after: (0 -> nil))

    assert reads
           |> Enum.reject(&is_nil/1)
           |> Enum.frequencies()
           |> Map.values()
           |> Enum.all?(&(&1 == 1))
  end

  test "anything but a schema object has no fields" do
    assert Fields.of(nil, &none/1) == []
    assert Fields.of(true, &none/1) == []
  end
end
