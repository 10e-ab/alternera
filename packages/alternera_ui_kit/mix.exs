defmodule AlterneraUiKit.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_ui_kit,
      version: "0.1.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the chart's colocated hook for the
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
      {:phoenix_live_view, "~> 1.2.0"},
      {:jason, "~> 1.2"}
    ]
  end
end
