defmodule AlterneraResourceSdk.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera_resource_sdk,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      env: [host: AlterneraProxy.Resource.Test.Host]
    ]
  end

  # The sample domain the SDK's own tests run the contract kit on.
  defp elixirc_paths(:test), do: ["lib", "test/fixtures"]
  defp elixirc_paths(_), do: ["lib"]

  # Inside a proxy build these resolve to the proxy's locked copies; the
  # package's own `mix.lock` is a copy of the proxy's, so its tests run on
  # the same versions.
  defp deps do
    [
      {:ash, "~> 3.37"},
      {:ash_postgres, "~> 2.15"},
      {:ash_json_api, "~> 1.8"},
      {:ash_paper_trail, "~> 0.8"},
      {:spark, "~> 2.7"},
      # The SAT solver Ash policies need, as in the proxy.
      {:picosat_elixir, "~> 0.2"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      {:jason, "~> 1.2"}
    ]
  end
end
