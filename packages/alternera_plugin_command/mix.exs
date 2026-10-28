defmodule AlterneraPluginCommand.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_command,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the editor's colocated hooks, if it ever
      # has any (`_build/<env>/phoenix-colocated/alternera_plugin_command/`),
      # which the proxy's `mix alternera.plugin_assets` imports into its bundle.
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # The command hosts' registries and pools start with the package, a
  # dependency of the proxy's application, so they are up before any
  # pipeline calls them.
  def application do
    [
      mod: {AlterneraProxy.Plugins.Command.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:alternera_plugin_sdk, path: "../alternera_plugin_sdk"},
      {:alternera_plugin_editor, path: "../alternera_plugin_editor"},
      # The plugin hosts' runtime and the step it runs.
      {:alternera_plugin_hosts, path: "../alternera_plugin_hosts"}
    ]
  end
end
