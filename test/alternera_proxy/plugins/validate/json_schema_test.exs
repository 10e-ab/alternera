defmodule AlterneraProxy.Plugins.Validate.JsonSchemaTest do
  @moduledoc """
  The compiled-schema cache of `Plugins.Validate.JsonSchema`: each schema is
  checked against its own build, never another's, and the cache is
  bounded.
  """
  # async: false — the cache is the application's shared `:pipelines_cache`
  # table, and the bound test fills and empties it.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Plugins.Validate.JsonSchema

  defp cached_schemas do
    :ets.match(:pipelines_cache, {{:plugin_cache, "validate", :_}, :"$1", :_}) |> length()
  end

  test "two schemas are each checked against their own build" do
    strict = %{"type" => "object", "required" => ["a"]}
    loose = %{"type" => "object"}

    assert :ok = JsonSchema.validate(loose, %{})
    assert {:error, [_ | _]} = JsonSchema.validate(strict, %{})
    assert :ok = JsonSchema.validate(loose, %{})
    assert :ok = JsonSchema.validate(strict, %{"a" => 1})
  end

  test "a member the body names is shown as * when long or with a control character" do
    schema = %{"type" => "object", "additionalProperties" => %{"type" => "string"}}
    long = String.duplicate("k", 200)

    assert {:error, errors} =
             JsonSchema.validate(schema, %{long => 1, "bad\nname" => 2, "ok" => 3})

    paths = Enum.map(errors, & &1.path)
    assert "$.ok" in paths
    assert Enum.count(paths, &(&1 == "$.*")) == 2
    refute Enum.any?(paths, &String.contains?(&1, long))
  end

  test "a remote $ref is refused, never fetched: no :xema loader fetches" do
    assert Application.get_env(:xema, :loader) in [nil, Xema.NoLoader]
    assert {:error, _reason} = JsonSchema.check(%{"$ref" => "http://169.254.169.254/schema.json"})
  end

  test "the cache holds at most 512 schemas" do
    for n <- 1..600 do
      assert :ok = JsonSchema.validate(%{"type" => "object", "title" => "s#{n}"}, %{})
    end

    assert cached_schemas() <= 512
    assert cached_schemas() > 0
  end
end
