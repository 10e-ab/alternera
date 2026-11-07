defmodule AlterneraPluginValidate.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_validate,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the editor's colocated hooks, if it ever
      # has any (`_build/<env>/phoenix-colocated/alternera_plugin_validate/`),
      # which the proxy's `mix alternera.plugin_assets` imports into its bundle.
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
      # JSON Schema drafts 4, 6 and 7 (`Plugins.Validate.JsonSchema`).
      {:json_xema, "~> 0.6"}
    ]
  end
end
