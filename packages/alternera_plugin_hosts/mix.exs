defmodule AlterneraPluginHosts.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_hosts,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # No application module: each kind's plugin package starts its own
  # `PluginHosts.Supervisor`.
  def application do
    [extra_applications: [:logger, :crypto, :public_key, :ssl]]
  end

  defp deps do
    [
      {:alternera_plugin_sdk, path: "../alternera_plugin_sdk"},
      # The step editor core (`PluginHosts.StepEditor`).
      {:alternera_plugin_editor, path: "../alternera_plugin_editor"},
      # MessagePack payloads of a host over Ports (`PluginHosts.Frame`).
      {:msgpax, "~> 2.4"},
      # The per-start certificate of a host over HTTPS (`PluginHosts.Host`).
      {:x509, "~> 0.9"},
      {:jason, "~> 1.2"}
    ]
  end
end
