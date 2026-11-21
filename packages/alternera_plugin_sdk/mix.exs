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
    [
      mod: {AlterneraProxy.Plugin.Application, []},
      extra_applications: [:logger, :inets],
      env: [host: AlterneraProxy.Plugin.Test.Host]
    ]
  end

  defp deps do
    [
      {:jason, "~> 1.2"},
      # JSON Schema 2020-12 and draft 7 (`Plugin.Provisional.JsonSchema`).
      {:jsv, "~> 0.27.0"},
      # JSON Schema drafts 4 and 6, as read before `jsv`.
      {:json_xema, "~> 0.6"}
    ]
  end
end
