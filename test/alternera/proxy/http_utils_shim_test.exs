defmodule Alternera.Proxy.HttpUtilsShimTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.HttpUtils

  @compilers [
    "lib/alternera/pipelines/compiler.ex",
    "lib/alternera/testing/tests_compiler.ex"
  ]
  @generated_call ~r/Alternera\.Proxy\.HttpUtils\.(\w+\??)\(/

  test "the shim is what the compilers generate calls to" do
    generated =
      @compilers
      |> Enum.flat_map(fn file -> Regex.scan(@generated_call, File.read!(file)) end)
      |> Enum.map(fn [_call, name] -> String.to_existing_atom(name) end)
      |> Enum.uniq()

    assert Enum.sort(generated) == Enum.sort(Keyword.keys(HttpUtils.__info__(:functions)))
  end
end
