defmodule ReactiveProxy.RoutingRules.RulesCompilerOptionsTest do
  @moduledoc """
  `compiler_options` reach the compiler from the rules page and from the
  test API's compile endpoint, where they are whatever JSON the caller sent.
  The generated module's `record_execution?/0` is built from one of them, so
  the value is read as a boolean and nothing else of it reaches the source.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.RulesCompiler

  defp compile(compiler_options) do
    RulesCompiler.compile_rules(Ecto.UUID.generate(), [],
      version: 1,
      compiler_options: compiler_options
    )
  end

  defp record_execution(compiler_options) do
    assert {:ok, result} = compile(compiler_options)
    result.module_name.record_execution?()
  end

  test "defaults to true" do
    assert record_execution(%{}) === true
  end

  test "false is honoured under an atom key and under a string key" do
    assert record_execution(%{record_execution: false}) === false
    assert record_execution(%{"record_execution" => false}) === false
  end

  test "true is honoured under either key" do
    assert record_execution(%{record_execution: true}) === true
    assert record_execution(%{"record_execution" => true}) === true
  end

  test "the strings a form or a JSON client may send are read as booleans" do
    assert record_execution(%{"record_execution" => "false"}) === false
    assert record_execution(%{"record_execution" => "true"}) === true
  end

  test "any other value compiles as the default and is not written into the source" do
    for value <- ["sometimes", 1, nil, %{"nested" => true}, ["false"]] do
      assert {:ok, result} = compile(%{"record_execution" => value})
      assert result.module_name.record_execution?() === true
      assert result.source =~ "def record_execution?, do: true"
    end
  end
end
