defmodule AlterneraResourceUi.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_resource_ui,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      # The LiveView compiler writes colocated hooks for the proxy's
      # `mix alternera.plugin_assets` to bundle.
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger], env: [host: AlterneraProxy.Resource.UI.Test.Host]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Inside a proxy build these resolve to the proxy's locked copies.
  defp deps do
    [
      {:alternera_resource_sdk, path: "../alternera_resource_sdk"},
      {:alternera_ui_kit, path: "../alternera_ui_kit"},
      {:phoenix_live_view, "~> 1.2.0"},
      {:jason, "~> 1.4"},
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end
end
