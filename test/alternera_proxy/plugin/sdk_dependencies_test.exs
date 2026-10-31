defmodule AlterneraProxy.Plugin.SdkDependenciesTest do
  @moduledoc """
  The SDK under `AlterneraProxy.Plugin` calls nothing in
  `AlterneraProxy.Pipelines` or `AlterneraProxy.Proxy`: they depend on the
  SDK, never the other way round, and what the SDK needs from them comes
  through `Plugin.Host`. A beam's imports list its remote calls, whatever
  alias wrote them.

  `Proxy.Streaming.H1Grammar` is the one exception, a pure RFC 9110 grammar
  with no dependencies whose rules have to stay in one place.
  """
  use ExUnit.Case, async: true

  @forbidden ["Elixir.AlterneraProxy.Pipelines", "Elixir.AlterneraProxy.Proxy"]
  @allowed [AlterneraProxy.Proxy.Streaming.H1Grammar]
  @sdk "Elixir.AlterneraProxy.Plugin"

  defp sdk_modules do
    {:ok, modules} = :application.get_key(:alternera_proxy, :modules)

    Enum.filter(modules, fn module ->
      name = Atom.to_string(module)
      name == @sdk or String.starts_with?(name, @sdk <> ".")
    end)
  end

  defp forbidden?(called) do
    name = Atom.to_string(called)

    called not in @allowed and
      Enum.any?(@forbidden, &(name == &1 or String.starts_with?(name, &1 <> ".")))
  end

  defp forbidden_calls(module) do
    path = :code.which(module)
    {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(path, [:imports])

    for {called, _function, _arity} <- imports, forbidden?(called), uniq: true, do: called
  end

  test "the SDK holds the shared step modules" do
    modules = sdk_modules()

    for module <- [
          AlterneraProxy.Plugin.Body,
          AlterneraProxy.Plugin.Input,
          AlterneraProxy.Plugin.Location,
          AlterneraProxy.Plugin.StepOutputs,
          AlterneraProxy.Plugin.ValueType,
          AlterneraProxy.Plugin.Variables
        ] do
      assert module in modules
    end
  end

  test "no SDK module calls a Pipelines or Proxy module" do
    assert Map.new(sdk_modules(), &{&1, forbidden_calls(&1)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end
end
