defmodule AlterneraPluginSdk.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_sdk,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger, :inets], env: [host: AlterneraProxy.Plugin.Test.Host]]
  end

  defp deps do
    [{:jason, "~> 1.2"}]
  end
end
