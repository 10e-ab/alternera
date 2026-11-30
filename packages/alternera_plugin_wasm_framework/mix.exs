defmodule AlterneraPluginWasmFramework.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_wasm_framework,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # The application holds the node's limit on guests running at once
  # (`PluginWasmFramework.Slots`); each language plugin compiles its own module
  # when its package starts (`PluginWasmFramework.Modules.load/2`).
  def application do
    [
      mod: {AlterneraProxy.PluginWasmFramework.Application, []},
      extra_applications: [:logger, :crypto]
    ]
  end

  # The test guest's step (`test/support/`) is a plugin of the package's
  # own tests only.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:alternera_plugin_sdk, path: "../alternera_plugin_sdk"},
      {:alternera_plugin_editor, path: "../alternera_plugin_editor"},
      # The WebAssembly runtime binding (`PluginWasmFramework.Runtime.Wasmex`),
      # a precompiled NIF. Pinned: 0.16 and later are not taken without
      # asking (0.18.0 pins a runtime release candidate).
      {:wasmex, "0.15.1"},
      {:jason, "~> 1.2"},
      {:telemetry, "~> 1.0"}
    ]
  end
end
