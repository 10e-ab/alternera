defmodule AlterneraPluginCircuitBreaker.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_plugin_circuit_breaker,
      version: "0.9.0",
      elixir: "~> 1.19",
      # The LiveView compiler writes the editor's colocated hooks, if it ever
      # has any (`_build/<env>/phoenix-colocated/alternera_plugin_circuit_breaker/`),
      # which the proxy's `mix alternera.plugin_assets` imports into its bundle.
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # The gate's `Registry` and `DynamicSupervisor` start with the package, a
  # dependency of the proxy's application, so they are up before it is.
  def application do
    [
      mod: {Alternera.Plugins.CircuitBreaker.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      sdk(:alternera_plugin_sdk),
      sdk(:alternera_plugin_editor),
      {:telemetry, "~> 1.0"}
    ]
  end

  # The SDK's packages from Hex (their source is github.com/10e-ab/alternera-sdk),
  # or from a checkout of that repository when ALTERNERA_SDK_PATH names one,
  # while a contract and this code change together. Overridden: in a checkout
  # the SDK's packages name each other by path.
  defp sdk(app) do
    case System.get_env("ALTERNERA_SDK_PATH") do
      unset when unset in [nil, ""] ->
        # 0.10.7 adds the `inline:` promise and drops the JSON Schema check and the
        # header catalogue, which the editor has from 0.10.3; 0.10.6 refuses a JSON
        # number literal over 400 bytes; the UI kit stays at 0.10.1, the resource
        # packages at 0.10.0.
        requirement =
          case app do
            :alternera_plugin_sdk -> "~> 0.10.7"
            :alternera_plugin_editor -> "~> 0.10.3"
            :alternera_ui_kit -> "~> 0.10.1"
            _other -> "~> 0.10.0"
          end

        {app, requirement, override: true}

      checkout ->
        # Absolute only: Mix evaluates a package's mix.exs from that package's
        # directory, where a relative path names somewhere else.
        if Path.type(checkout) != :absolute,
          do: Mix.raise("ALTERNERA_SDK_PATH must be an absolute path, got: #{checkout}")

        {app, path: Path.join(checkout, Atom.to_string(app)), override: true}
    end
  end
end
