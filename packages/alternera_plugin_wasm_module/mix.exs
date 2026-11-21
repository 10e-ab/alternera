defmodule AlterneraPluginWasmModule.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_wasm_module,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the editor's colocated hook, the
      # configuration's colouring, which the proxy's
      # `mix alternera.plugin_assets` imports into its bundle.
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:alternera_plugin_sdk, path: "../alternera_plugin_sdk"},
      {:alternera_plugin_editor, path: "../alternera_plugin_editor"},
      # The WebAssembly runtime, the step, the upload and the editor.
      {:alternera_plugin_wasm_framework, path: "../alternera_plugin_wasm_framework"}
    ]
  end
end
