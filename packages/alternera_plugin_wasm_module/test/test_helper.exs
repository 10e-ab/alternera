# ALTERNERA_WASM_RUNTIME=port runs the suite on the port runtime
# (`Runtime.Port`, needs `mix alternera.wasm_host`) instead of wasmex.
if System.get_env("ALTERNERA_WASM_RUNTIME") == "port" do
  Application.put_env(
    :alternera_plugin_wasm_framework,
    :runtime,
    AlterneraProxy.PluginWasmFramework.Runtime.Port
  )
end

ExUnit.start(capture_log: true)
