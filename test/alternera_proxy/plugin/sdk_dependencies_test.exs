defmodule AlterneraProxy.Plugin.SdkDependenciesTest do
  @moduledoc """
  The SDK under `AlterneraProxy.Plugin` calls nothing in
  `AlterneraProxy.Pipelines`: pipelines depend on the SDK, never the other
  way round. A beam's imports list its remote calls, whatever alias wrote
  them.
  """
  use ExUnit.Case, async: true

  @pipelines "Elixir.AlterneraProxy.Pipelines"
  @sdk "Elixir.AlterneraProxy.Plugin"

  defp sdk_modules do
    {:ok, modules} = :application.get_key(:alternera_proxy, :modules)

    Enum.filter(modules, fn module ->
      name = Atom.to_string(module)
      name == @sdk or String.starts_with?(name, @sdk <> ".")
    end)
  end

  defp pipelines_calls(module) do
    path = :code.which(module)
    {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(path, [:imports])

    for {called, _function, _arity} <- imports,
        name = Atom.to_string(called),
        name == @pipelines or String.starts_with?(name, @pipelines <> "."),
        uniq: true,
        do: called
  end

  test "the SDK holds the shared step modules" do
    modules = sdk_modules()

    for module <- [
          AlterneraProxy.Plugin.Body,
          AlterneraProxy.Plugin.Input,
          AlterneraProxy.Plugin.Location,
          AlterneraProxy.Plugin.StepOutputs,
          AlterneraProxy.Plugin.ValueType
        ] do
      assert module in modules
    end
  end

  test "no SDK module calls a Pipelines module" do
    assert Map.new(sdk_modules(), &{&1, pipelines_calls(&1)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end
end
