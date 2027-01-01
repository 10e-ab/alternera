defmodule Alternera.JsonSchemaCacheTest do
  @moduledoc """
  `JsonSchema.validate_doc/3` keeps the sub-schemas it checks pieces
  against apart from the schemas themselves: a schema with more distinct
  pieces than the cache holds does not flush every tenant's compiled
  schemas.
  """
  use ExUnit.Case, async: true

  alias Alternera.JsonSchema
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.Provisional.Cache

  test "a schema with many distinct pieces leaves other schemas compiled" do
    other = %{"type" => "object", "required" => ["kept"]}
    assert :ok = JsonSchema.check(other)
    assert {:ok, _compiled} = Cache.get("json_schema", other)

    names = for i <- 1..600, do: "p#{i}"

    big = %{
      "type" => "object",
      "properties" =>
        Map.new(Enum.with_index(names), fn {n, i} -> {n, %{"maxLength" => i + 1}} end)
    }

    text = JSON.encode!(Map.new(names, &{&1, "x"}))
    {:ok, doc} = JsonDoc.open(text)

    assert :ok = JsonSchema.validate_doc(big, doc, small_piece_bytes: 1)
    assert {:ok, _compiled} = Cache.get("json_schema", other)
  end
end
