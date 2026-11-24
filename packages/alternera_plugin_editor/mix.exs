defmodule AlterneraPluginEditor.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_editor,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes colocated hooks and styles for the
      # proxy's `mix alternera.plugin_assets` to bundle.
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
      {:alternera_ui_kit, path: "../alternera_ui_kit"},
      {:phoenix_live_view, "~> 1.2.0"}
    ]
  end
end
