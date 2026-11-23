defmodule AlterneraProxy.Plugins.WasmOutsideWorkTest do
  @moduledoc """
  A WebAssembly language step's guest runs outside the BEAM's schedulers,
  so its step notes that time beside its reductions
  (`Plugin.Provisional.Reductions.add_outside/2`), under "WebAssembly",
  whether the program succeeds or fails.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Plugin.Provisional.Reductions
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Lua54

  defp run(source) do
    settings = %{"direction" => "response", "source" => source}
    step = PluginTest.step!(Lua54, settings)

    context =
      PluginTest.context(%{
        phase: :response_body,
        side: :response,
        tenant_vars: %{},
        tenant_id: "wasm-outside-#{System.unique_integer([:positive])}"
      })

    _ = Reductions.take_outside()
    PluginTest.run_step(step, :response_body, "{}", context)
  end

  test "a step that ran its guest notes the guest's time outside the BEAM" do
    _result = run("local n = 0 for i = 1, 20000 do n = n + i end")

    assert %{us: us, kinds: ["WebAssembly"]} = Reductions.take_outside()
    assert is_integer(us) and us > 0
  end

  test "a failed program's guest time is noted too" do
    capture_log(fn -> run(~s|error("no")|) end)
    assert %{kinds: ["WebAssembly"]} = Reductions.take_outside()
  end
end
