defmodule AlterneraPluginMap.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_map,
      version: "0.1.0",
      elixir: "~> 1.19",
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
      {:jason, "~> 1.2"}
    ]
  end
end
