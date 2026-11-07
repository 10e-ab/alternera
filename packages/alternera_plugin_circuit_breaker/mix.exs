defmodule AlterneraPluginCircuitBreaker.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_circuit_breaker,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the editor's colocated hooks, if it ever
      # has any (`_build/<env>/phoenix-colocated/alternera_plugin_circuit_breaker/`),
      # which the proxy's `mix alternera.plugin_assets` imports into its bundle.
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # The gate's `Registry` and `DynamicSupervisor` start with the package, a
  # dependency of the proxy's application, so they are up before it is.
  def application do
    [
      mod: {AlterneraProxy.Plugins.CircuitBreaker.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:alternera_plugin_sdk, path: "../alternera_plugin_sdk"},
      {:alternera_plugin_editor, path: "../alternera_plugin_editor"},
      {:telemetry, "~> 1.0"}
    ]
  end
end
