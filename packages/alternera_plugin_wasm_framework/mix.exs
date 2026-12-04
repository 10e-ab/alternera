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
      mod: {Alternera.PluginWasmFramework.Application, []},
      extra_applications: [:logger, :crypto]
    ]
  end

  # The test guest's step (`test/support/`) is a plugin of the package's
  # own tests only.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      sdk(:alternera_plugin_sdk),
      sdk(:alternera_plugin_editor),
      # The WebAssembly runtime binding (`PluginWasmFramework.Runtime.Wasmex`),
      # a precompiled NIF. Pinned: 0.16 and later are not taken without
      # asking (0.18.0 pins a runtime release candidate).
      {:wasmex, "0.18.1"},
      {:jason, "~> 1.2"},
      {:telemetry, "~> 1.0"}
    ]
  end

  # The SDK's packages (github.com/10e-ab/alternera-sdk), at its release tag
  # until they are on Hex, or from a checkout of that repository when
  # ALTERNERA_SDK_PATH names one, while a contract and this code change
  # together. Overridden: the SDK's packages name each other by path.
  defp sdk(app) do
    case System.get_env("ALTERNERA_SDK_PATH") do
      unset when unset in [nil, ""] ->
        {app,
         git: "https://github.com/10e-ab/alternera-sdk.git",
         tag: "v0.9.0",
         subdir: Atom.to_string(app),
         override: true}

      checkout ->
        # Absolute only: Mix evaluates a package's mix.exs from that package's
        # directory, where a relative path names somewhere else.
        if Path.type(checkout) != :absolute,
          do: Mix.raise("ALTERNERA_SDK_PATH must be an absolute path, got: #{checkout}")

        {app, path: Path.join(checkout, Atom.to_string(app)), override: true}
    end
  end
end
