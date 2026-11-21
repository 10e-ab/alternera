defmodule AlterneraProxy.Plugins.WasmModuleGuardsTest do
  @moduledoc """
  The upload's node guards: the off switch, the size cap and the rate a
  tenant compiles new modules at.
  """
  # Serial: the guards are the node's application environment, which
  # every test of the package reads.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Plugins.WasmModule
  alias AlterneraProxy.PluginWasmFramework.Upload

  @app :alternera_plugin_wasm_module
  @json_fields Path.expand("../priv/examples/json_fields.wasm", __DIR__)

  setup do
    on_exit(fn ->
      for key <- [:uploads_enabled, :max_module_bytes, :uploads_per_minute],
          do: Application.delete_env(@app, key)
    end)
  end

  defp accept(tenant, bytes), do: Upload.accept(WasmModule.language(), tenant, "u1", "m.wasm", bytes)

  test "uploads turned off are refused" do
    Application.put_env(@app, :uploads_enabled, false)
    assert {:error, "Uploads of WebAssembly modules are turned off on this node."} =
             accept("guards-off", File.read!(@json_fields))
  end

  test "a file over the cap is refused with both sizes" do
    Application.put_env(@app, :max_module_bytes, 1024)
    assert {:error, message} = accept("guards-size", File.read!(@json_fields))
    assert message =~ "The file is 146 KB; a module may be at most 1 KB."
  end

  test "a tenant past its compiles a minute is refused; a stored file is not" do
    Application.put_env(@app, :uploads_per_minute, 1)
    bytes = File.read!(@json_fields)
    tenant = "guards-rate-#{System.unique_integer([:positive])}"

    assert {:ok, _accepted} = accept(tenant, bytes)
    assert {:ok, %{new?: false}} = accept(tenant, bytes)

    # Another module: a new compile.
    other = bytes <> <<0, 4, 1, ?x, 0, 0>>
    assert {:error, message} = accept(tenant, other)
    assert message =~ "This tenant compiled 1 new modules in the last minute; try again in"
  end
end
