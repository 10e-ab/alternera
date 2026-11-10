defmodule AlterneraPluginRewrite.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_rewrite,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  # No editor of its own: `editor/0` names the proxy's built-in one,
  # `{:builtin, :transform}`, so the package needs no editor contract.
  defp deps do
    [{:alternera_plugin_sdk, path: "../alternera_plugin_sdk"}]
  end
end
