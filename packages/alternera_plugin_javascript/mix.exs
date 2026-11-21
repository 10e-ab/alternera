defmodule AlterneraPluginJavascript.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_javascript,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the editor's colocated hook, the
      # JavaScript colouring (`_build/<env>/phoenix-colocated/alternera_plugin_javascript/`),
      # which the proxy's `mix alternera.plugin_assets` imports into its bundle.
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # The application compiles the JavaScript module when the package starts,
  # so the first step does not wait for it.
  def application do
    [
      mod: {AlterneraProxy.Plugins.Javascript.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:alternera_plugin_sdk, path: "../alternera_plugin_sdk"},
      {:alternera_plugin_editor, path: "../alternera_plugin_editor"},
      # The WebAssembly runtime, the step and its editor this plugin runs.
      {:alternera_plugin_wasm_framework, path: "../alternera_plugin_wasm_framework"}
    ]
  end
end
