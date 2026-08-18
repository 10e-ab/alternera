defmodule ReactiveProxy.MixProject do
  use Mix.Project

  def project do
    [
      app: :reactive_proxy,
      version: "0.1.0",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      consolidate_protocols: Mix.env() != :dev,
      test_coverage: [tool: ExCoveralls],
      preferred_cli_env: [
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test,
        "coveralls.github": :test
      ]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {ReactiveProxy.Application, []},
      extra_applications: [:logger, :runtime_tools, :observer, :wx, :os_mon]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:usage_rules, "~> 1.2", only: :dev, runtime: false},
      # Direct dependency: used by prod code (SSL cert generation/validation,
      # secure ingress endpoint provisioning). Previously only transitive via
      # a dev-only dep, so prod releases shipped without it (UndefinedFunctionError).
      {:x509, "~> 0.9"},
      {:bcrypt_elixir, "~> 3.0"},
      {:picosat_elixir, "~> 0.2"},
      {:absinthe_phoenix, "~> 2.0"},
      {:sourceror, "~> 1.8"},
      {:open_api_spex, "~> 3.0"},
      {:ash_cloak, "~> 0.1"},
      {:cloak, "~> 1.0"},
      {:cloak_ecto, "~> 1.3"},
      {:ash_ai, "~> 0.2"},
      {:tidewave, "~> 0.6", only: [:dev]},
      {:mishka_chelekom, "~> 0.0", only: [:dev]},
      {:live_debugger, "~> 1.0", only: [:dev], runtime: false},
      # {:kino, "~> 0.14", only: [:dev]},
      {:ash_admin, "~> 1.1"},
      {:ash_authentication_phoenix, "~> 2.0"},
      {:ash_authentication, "~> 4.10"},
      {:ash_postgres, "~> 2.0"},
      {:ash_json_api, "~> 1.0"},
      {:ash_graphql, "~> 1.0"},
      {:ash_phoenix, "~> 2.0"},
      {:ash_paper_trail, "~> 0.5"},
      {:ash, "~> 3.7"},
      {:igniter, "~> 0.8"},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto, "~> 3.14", override: true},
      {:ecto_sql, "~> 3.14", override: true},
      {:postgrex, ">= 0.0.0"},
      {:phoenix_html, "~> 4.2"},
      {:phoenix_live_reload, "~> 1.6", only: :dev},
      {:phoenix_live_view, "~> 1.2.0"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.8.3"},
      {:ecto_psql_extras, "~> 0.8"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      {:gen_smtp, "~> 1.2"},
      {:req, "~> 0.6"},

      # Mint is used by the legacy WebSocket bridging path (via
      # mint_web_socket) and directly by ReplayExecutor, which needs
      # `case_sensitive_headers: true` for casing-faithful replays (Req
      # force-lowercases header names). Declared explicitly so deleting
      # mint_web_socket with the legacy WS path doesn't silently drop
      # ReplayExecutor's dependency.
      {:mint, "~> 1.4"},
      {:mint_web_socket, "~> 1.0"},
      {:nimble_pool, "~> 1.0"},
      {:castore, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:yaml_elixir, "~> 2.9"},
      {:brotli, "~> 0.3"},
      {:ezstd, "~> 1.0"},
      {:warpath, "~> 0.6"},
      {:sweet_xml, "~> 0.7"},
      {:dns_cluster, "~> 0.2.0"},
      {:bandit, "~> 1.5"},
      {:tzdata, "~> 1.1"},
      # Log rotation is handled by Erlang's built-in :logger_std_h handlers
      # No external dependencies needed (OTP 21+)
      {:oban, "~> 2.20"},
      # Included in all envs (like live_dashboard) so the router compiles in
      # prod: the dead `if dev_routes` branch still expands `import
      # Oban.Web.Router`. The /dev/oban routes themselves stay dev/test-only.
      {:oban_web, "~> 2.11"},
      {:crontab, "~> 1.1"},

      # Test dependencies
      {:ex_machina, "~> 2.7", only: :test},
      {:mox, "~> 1.0", only: :test},
      # Using forked version with GenServer timeout fix for large payloads (1MB+)
      {:test_server,
       github: "johan-carlsson/test_server",
       branch: "large-payload-timeout-fix",
       only: [:test, :dev]},
      {:plug_cowboy, "~> 2.7", only: [:test, :dev]},
      {:floki, "~> 0.35", only: :test},
      {:excoveralls, "~> 0.17", only: :test},
      {:uniq, "~> 0.6"},
      {:stream_data, "~> 1.0"},
      {:benchee, "~> 1.2", only: [:dev, :test]},
      {:sobelow, "~> 0.13", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:recon, "~> 2.5", only: [:dev, :test]}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ash.setup", "assets.setup", "assets.build", "run priv/repo/seeds.exs"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "ash.setup --quiet", "test"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["tailwind reactive_proxy", "esbuild reactive_proxy"],
      "assets.deploy": [
        "tailwind reactive_proxy --minify",
        "esbuild reactive_proxy --minify",
        "phx.digest"
      ],
      # `credo --strict` runs BEFORE `test`: CI gates on it, it takes ~11s
      # against the full suite's ~35s, and every finding it reports is a
      # push-then-fail round trip when discovered on CI instead of here.
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format",
        "credo --strict",
        "test"
      ],
      "test.system": [
        "cmd bash system_test/support/setup_test_network.sh",
        "cmd elixir scripts/run_integration_tests.exs"
      ]
    ]
  end
end
