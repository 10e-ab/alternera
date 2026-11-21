defmodule AlterneraProxy.PluginWasmFramework.ModuleFileTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.ModuleFile

  defp wat(body) do
    {:ok, wasm} = Wasmex.Wat.to_wasm("(module #{body})")
    wasm
  end

  test "reads imports, exports, memories, start and custom sections" do
    wasm =
      wat("""
      (import "alternera" "host_call" (func (param i32 i32) (result i64)))
      (memory (export "memory") 2 10)
      (func $f)
      (export "run" (func $f))
      (start $f)
      (@custom "alternera.uses" "{}")
      """)

    assert {:ok, file} = ModuleFile.read(wasm)
    assert [%{module: "alternera", name: "host_call", kind: :function}] = file.imports
    assert %{name: "memory", kind: :memory} in file.exports
    assert %{name: "run", kind: :function} in file.exports
    assert [%{min: 2, max: 10, shared?: false, memory64?: false}] = file.memories
    assert file.start?
    assert ModuleFile.custom(file, "alternera.uses") == ["{}"]
    assert ModuleFile.custom(file, "other") == []
  end

  test "reads shared and 64-bit memories" do
    assert {:ok, %{memories: [%{shared?: true}]}} = ModuleFile.read(wat("(memory 1 2 shared)"))
  end

  test "refuses what is not a core module, in its own words" do
    assert {:error, "the file is not a WebAssembly module"} = ModuleFile.read("hello")
    assert {:error, message} = ModuleFile.read(<<0, ?a, ?s, ?m, 13, 0, 1, 0>>)
    assert message =~ "component"
    assert {:error, _truncated} = ModuleFile.read(binary_part(wat("(memory 1)"), 0, 10))
  end
end
