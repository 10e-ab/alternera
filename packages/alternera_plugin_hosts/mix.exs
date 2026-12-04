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
      sdk(:alternera_plugin_sdk),
      # The step editor core (`PluginHosts.StepEditor`).
      sdk(:alternera_plugin_editor),
      # MessagePack payloads of a host over Ports (`PluginHosts.Frame`).
      {:msgpax, "~> 2.4"},
      # The per-start certificate of a host over HTTPS (`PluginHosts.Host`).
      {:x509, "~> 0.9"},
      {:jason, "~> 1.2"}
    ]
  end

  # The SDK's packages (github.com/10e-ab/alternera-sdk), at its release tag
  # until they are on Hex, or from a checkout of that repository when
  # ALTERNERA_SDK_PATH names one, while a contract and this code change
  # together. Overridden: the SDK's packages name each other by path.
  defp sdk(app) do
    case System.get_env("ALTERNERA_SDK_PATH") do
      unset when unset in [nil, ""] ->
        {app,
         git: "https://github.com/10e-ab/alternera-sdk.git",
         tag: "v0.9.0",
         subdir: Atom.to_string(app),
         override: true}

      checkout ->
        # Absolute only: Mix evaluates a package's mix.exs from that package's
        # directory, where a relative path names somewhere else.
        if Path.type(checkout) != :absolute,
          do: Mix.raise("ALTERNERA_SDK_PATH must be an absolute path, got: #{checkout}")

        {app, path: Path.join(checkout, Atom.to_string(app)), override: true}
    end
  end
end
