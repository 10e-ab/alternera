defmodule ReactiveProxy.JsonSchemaTest do
  @moduledoc """
  The compiled-schema cache of `ReactiveProxy.JsonSchema`: each schema is
  checked against its own build, never another's, and the cache is
  bounded.
  """
  # async: false — the cache is the application's shared `:pipelines_cache`
  # table, and the bound test fills and empties it.
  use ExUnit.Case, async: false

  alias ReactiveProxy.JsonSchema

  defp cached_schemas do
    :ets.match(:pipelines_cache, {{:json_schema, :_}, :"$1", :_}) |> length()
  end

  test "two schemas are each checked against their own build" do
    strict = %{"type" => "object", "required" => ["a"]}
    loose = %{"type" => "object"}

    assert :ok = JsonSchema.validate(loose, %{})
    assert {:error, [_ | _]} = JsonSchema.validate(strict, %{})
    assert :ok = JsonSchema.validate(loose, %{})
    assert :ok = JsonSchema.validate(strict, %{"a" => 1})
  end

  test "the cache holds at most 512 schemas" do
    for n <- 1..600 do
      assert :ok = JsonSchema.validate(%{"type" => "object", "title" => "s#{n}"}, %{})
    end

    assert cached_schemas() <= 512
    assert cached_schemas() > 0
  end
end
