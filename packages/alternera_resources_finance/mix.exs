defmodule AlterneraResourcesFinance.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_resources_finance,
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
      {:alternera_resource_sdk, path: "../alternera_resource_sdk"}
    ]
  end
end
