defmodule Alternera.MixProject do
  use Mix.Project

  def project do
    [
      app: :alternera,
      version: "0.9.0",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      # A permanent application takes the VM down with it when it stops, so
      # whatever supervises the VM (Docker's restart policy) starts it again.
      # scripts/docker-entrypoint.sh asks for that in dev: a dev server whose
      # application has exited is otherwise a live VM serving nothing.
      start_permanent:
        Mix.env() == :prod or System.get_env("ALTERNERA_START_PERMANENT") == "true",
      aliases: aliases(),
      deps: deps() ++ plugin_deps(),
      lockfile: lockfile(),
      compilers: [:boundary, :phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      # Dev leaves protocols unconsolidated so the code reloader picks up a
      # new implementation. An unconsolidated dispatch looks the
      # implementation up on every call (`Code.ensure_compiled/1`), which
      # adds work to every request, so a dev server that is measured
      # (a load run) is started with CONSOLIDATE_PROTOCOLS=true.
      consolidate_protocols:
        Mix.env() != :dev or System.get_env("CONSOLIDATE_PROTOCOLS") == "true",
      # The release is `alternera_server`, not `alternera`: the command-line
      # client (github.com/10e-ab/alternera-cli) is the program called `alternera`.
      releases: [alternera_server: [applications: [alternera: :permanent]]],
      # Advisories reviewed and found not to apply; `mix hex.audit` and
      # `mix deps.get` list them under "Ignored" instead of failing.
      # CVE-2026-95105: Cloak's AES-CTR cipher is unauthenticated. The vault
      # (config/runtime.exs) uses Cloak.Ciphers.AES.GCM for both its tags
      # and nothing in the tree names the CTR cipher. No fixed release yet;
      # drop this entry when Cloak ships one.
      # CVE-2026-117656: Assent's Apple strategy trusts the unsigned `user`
      # callback parameter. It comes in through ash_authentication, whose
      # stable releases cap assent below 0.3; the fix is 0.3.2. Only the
      # password and api_key strategies are configured and nothing calls
      # Assent. Drop this entry when a stable ash_authentication allows
      # assent 0.3.2, and before adding any Apple sign-in.
      hex: [ignore_advisories: ["CVE-2026-95105", "CVE-2026-117656"]],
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
      mod: {Alternera.Application, []},
      extra_applications: [:logger, :runtime_tools, :observer, :wx, :os_mon]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test, "test.changed": :test, "assistant.eval": :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # The first-party packages from other repositories (tracked), and this
  # installation's own plugins (git-ignored, usually absent, written by
  # `mix alternera.plugin`): plain data files, `%{deps: [...], ...}`
  # (docs/WRITING_PLUGINS.md).
  @plugin_packages Path.expand("config/plugin_packages.exs", __DIR__)
  @plugins_file Path.expand("config/plugins.exs", __DIR__)
  @plugins_lock Path.expand("plugins.lock", __DIR__)

  defp plugin_deps, do: plugin_deps(@plugin_packages) ++ plugin_deps(@plugins_file)

  defp plugin_deps(file) do
    if File.exists?(file) do
      case Code.eval_file(file) do
        {%{} = list, _binding} ->
          list |> Map.get(:deps, []) |> List.wrap() |> Enum.map(&package_dep/1)

        {other, _binding} ->
          Mix.raise("#{Path.relative_to_cwd(file)} must hold a map, got: #{inspect(other)}")
      end
    else
      []
    end
  end

  # A dep from Hex, or from a checkout when the env var `checkout:` names
  # holds one (an absolute path, while the package and this code change
  # together): `"ENV"` is the package's own repository, `{"ENV", :subdir}` a
  # repository of several packages, each in a directory named after it. A
  # dep without `checkout:` is taken as written.
  defp package_dep({app, requirement, opts}) when is_binary(requirement) and is_list(opts) do
    {checkout, opts} = Keyword.pop(opts, :checkout)

    case checkout_path(app, checkout) do
      nil when opts == [] -> {app, requirement}
      nil -> {app, requirement, opts}
      path -> {app, [path: path] ++ opts}
    end
  end

  defp package_dep(dep), do: dep

  defp checkout_path(_app, nil), do: nil
  defp checkout_path(app, {env, :subdir}), do: checkout_path(app, env, &Path.join(&1, "#{app}"))
  defp checkout_path(app, env) when is_binary(env), do: checkout_path(app, env, & &1)

  defp checkout_path(_app, env, to_path) do
    case System.get_env(env) do
      unset when unset in [nil, ""] ->
        nil

      checkout ->
        # Absolute only: Mix evaluates a package's mix.exs from that
        # package's directory, where a relative path names somewhere else.
        if Path.type(checkout) != :absolute,
          do: Mix.raise("#{env} must be an absolute path, got: #{checkout}")

        to_path.(checkout)
    end
  end

  # With a plugins file the lock is `plugins.lock`, seeded from `mix.lock`, so
  # that a build with plugins changes no tracked file; mix.exs warns when
  # `mix.lock` has moved on since (lib/mix/plugins_lock.exs).
  defp lockfile do
    cond do
      not File.exists?(@plugins_file) ->
        "mix.lock"

      File.exists?(@plugins_lock) ->
        plugins_lock().warn(__DIR__)
        "plugins.lock"

      true ->
        plugins_lock().seed(__DIR__)
        "plugins.lock"
    end
  end

  # An `.exs`: loaded here, before anything is compiled, and the
  # application does not compile it too.
  defp plugins_lock do
    module = Alternera.MixProject.PluginsLock

    unless Code.ensure_loaded?(module),
      do: Code.require_file("lib/mix/plugins_lock.exs", __DIR__)

    module
  end

  # A function alias, not a task in lib/: it has to run while the locks
  # disagree, and Mix checks the dependencies against the lock before it
  # runs a task of the project.
  defp sync_plugins_lock(_args) do
    case plugins_lock().sync(__DIR__) do
      [] ->
        Mix.shell().info("plugins.lock holds what mix.lock changed already")

      taken ->
        Mix.shell().info("Took from mix.lock: #{Enum.join(taken, ", ")}")
        Mix.Task.run("deps.get")
    end
  end

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:usage_rules, "~> 1.2", only: :dev, runtime: false},
      # Compile-time check that the core (`Alternera`) does not reach the
      # web layer (`AlterneraWeb`); see `Alternera`'s boundary.
      {:boundary, "~> 0.12.0", runtime: false},
      # Direct dependency: used by prod code (SSL cert generation/validation,
      # secure ingress endpoint provisioning). Previously only transitive via
      # a dev-only dep, so prod releases shipped without it (UndefinedFunctionError).
      {:x509, "~> 0.9"},
      {:bcrypt_elixir, "~> 3.0"},
      {:picosat_elixir, "~> 0.2"},
      # `.formatter.exs` loads Spark.Formatter (through Alternera.SparkFormatter,
      # below), and `mix precommit` runs `format`
      # under MIX_ENV=test — so sourceror has to be present in :test, not only
      # :dev. It used to arrive transitively through igniter, which made this
      # declaration look redundant; 17f460c9 dropped it and scoped igniter to
      # :dev in the same commit, taking sourceror out of :test entirely.
      #
      # The failure hides behind a warm build: spark wraps the whole formatter in
      # `if Code.ensure_loaded?(Sourceror)` at ITS compile time, so a _build that
      # predates 17f460c9 keeps the real formatter and passes, while any clean
      # build (CI, a fresh clone, a new worktree, `mix clean`) compiles the
      # raising stub instead and fails `mix precommit` on its first step.
      {:sourceror, "~> 1.8", only: [:dev, :test]},
      # The `.formatter.exs` plugin that runs Spark.Formatter only on the
      # files that use a Spark DSL (its moduledoc says why).
      {:alternera_spark_formatter,
       path: "packages/alternera_spark_formatter", only: [:dev, :test], runtime: false},
      {:open_api_spex, "~> 3.0"},
      {:cloak, "~> 1.0"},
      {:ash_ai, "~> 1.0"},
      {:tidewave, "~> 0.9", only: [:dev]},
      {:live_debugger, "~> 1.0", only: [:dev], runtime: false},
      # {:kino, "~> 0.14", only: [:dev]},
      {:ash_admin, "~> 1.1"},
      {:ash_authentication_phoenix, "~> 2.0"},
      {:ash_authentication, "~> 4.10"},
      {:ash_postgres, "~> 2.0"},
      {:ash_json_api, "~> 1.9"},
      {:ash_phoenix, "~> 2.0"},
      {:ash_paper_trail, "~> 0.5"},
      {:ash, "~> 3.43"},
      {:igniter, "~> 0.8", only: [:dev]},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto, "~> 3.14", override: true},
      {:ecto_sql, "~> 3.14", override: true},
      {:postgrex, ">= 0.0.0"},
      {:phoenix_html, "~> 4.2"},
      {:phoenix_live_reload, "~> 1.6", only: :dev},
      {:phoenix_live_view, "~> 1.2.0"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.9.1"},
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

      # User documentation (docs/user/*.md) is compiled into AlterneraWeb.UserDocs
      # at build time: EarmarkParser parses the Markdown, Makeup highlights code blocks,
      # AlterneraWeb.UserDocs.Html writes the HTML.
      {:earmark_parser, "~> 1.4.46"},
      {:makeup, "~> 1.2"},
      {:makeup_elixir, "~> 1.0"},
      {:makeup_json, "~> 1.0"},

      # The Script pipeline plugin runs tenant-authored Lua in Luerl, a Lua 5.3
      # implementation in pure Erlang: no NIF, so a script cannot take the VM
      # down, and every call runs in a process with heap and time limits
      # (`Alternera.Plugins.Script.Sandbox`).
      {:luerl, "~> 1.5"},

      # Mint is used directly by ReplayExecutor, which needs
      # `case_sensitive_headers: true` for casing-faithful replays (Req
      # force-lowercases header names). The legacy WebSocket bridging path
      # that also pulled in mint_web_socket is gone -- the streaming WS path
      # (WebSocketRelay) is Mint.WebSocket-free -- so that dep was dropped.
      {:mint, "~> 1.12"},
      # 1.2 has `cast_after/3`. Not 1.3 without a look: `H1NimbleWorker.terminate_pool/2`
      # reads the pool's own state and its mailbox messages.
      {:nimble_pool, "~> 1.2.0"},
      {:castore, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      # JWT verification at the reverse door (Proxy.JwtSignIn), already locked
      # through joken.
      {:jose, "~> 1.11"},
      sdk(:alternera_plugin_sdk),
      sdk(:alternera_plugin_editor),
      # The proxy's look as components, under both UI contracts.
      sdk(:alternera_ui_kit),
      {:alternera_plugin_map, path: "packages/alternera_plugin_map"},
      # Resource packages (spec 069): the contract. The first-party reference
      # package is in config/plugin_packages.exs.
      sdk(:alternera_resource_sdk),
      # The contract of a resource package's own UI.
      sdk(:alternera_resource_ui),
      {:alternera_plugin_throttle, path: "packages/alternera_plugin_throttle"},
      {:alternera_plugin_circuit_breaker, path: "packages/alternera_plugin_circuit_breaker"},
      {:alternera_plugin_response_cache, path: "packages/alternera_plugin_response_cache"},
      # The JSON Schema check the proxy and the two Validate plugins share.
      {:alternera_json_schema, path: "packages/alternera_json_schema"},
      {:alternera_plugin_validate, path: "packages/alternera_plugin_validate"},
      {:alternera_plugin_validate_api, path: "packages/alternera_plugin_validate_api"},
      {:alternera_plugin_serve_api, path: "packages/alternera_plugin_serve_api"},
      {:alternera_plugin_api_docs, path: "packages/alternera_plugin_api_docs"},
      {:alternera_plugin_set, path: "packages/alternera_plugin_set"},
      {:alternera_plugin_rewrite, path: "packages/alternera_plugin_rewrite"},
      {:alternera_plugin_transform, path: "packages/alternera_plugin_transform"},
      {:alternera_plugin_script, path: "packages/alternera_plugin_script"},
      {:alternera_plugin_request, path: "packages/alternera_plugin_request"},
      # CSV import and export of resource records (spec 069, FR-014).
      {:nimble_csv, "~> 1.2"},
      {:yaml_elixir, "~> 2.9"},
      {:brotli, "~> 0.3"},
      {:ezstd, "~> 1.0"},
      {:warpath, "~> 0.6"},
      {:sweet_xml, "~> 0.7"},
      {:dns_cluster, "~> 0.3.0"},
      # The owner node of a synchronized pipeline store key (`Pipelines.Store.Ring`).
      {:ex_hash_ring, "~> 7.0"},
      {:bandit, "~> 1.5"},
      {:tz, "~> 0.28"},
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
      # Upstream 0.1.21 plus one patch: the instance's dispatch call gets a
      # two-minute timeout instead of GenServer's five-second default, which a
      # handler reading a multi-MB body at flow-controlled pace exceeds. Hex
      # 0.1.22 and upstream main still make the bare call. The value is read
      # with compile_env, so it cannot be changed at runtime.
      {:test_server,
       github: "johan-carlsson/test_server", tag: "v0.1.21-dispatch-timeout", only: [:test, :dev]},
      {:floki, "~> 0.35", only: :test},
      # Feature tests that drive forms by their labels and follow the page the
      # way a user does; see test/support/feature_case.ex.
      {:phoenix_test, "~> 0.14.0", only: :test, runtime: false},
      {:excoveralls, "~> 0.17", only: :test},
      {:uniq, "~> 0.6"},
      {:stream_data, "~> 1.0"},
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
      "alternera.sync_plugins_lock": &sync_plugins_lock/1,
      # The resource packages' migrations run after the proxy's (spec 069); the
      # `ecto.setup` and `test` aliases reach them through this one.
      "ecto.migrate": ["ecto.migrate", "alternera.resources.migrate"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "ash.setup --quiet", "test"],
      # The same suite as N parallel BEAMs, one database each — ~60s against
      # ~95s, because the `async: false` modules no longer queue behind one
      # another. Takes `mix test` arguments; `--help` documents the knobs.
      "test.parallel": ["cmd ./scripts/run_parallel_tests.sh"],
      # The generated asset files are git-ignored, so a fresh checkout has none.
      "phx.server": ["alternera.plugin_assets", "phx.server"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": [
        "alternera.plugin_assets",
        "tailwind alternera",
        "esbuild alternera",
        "esbuild docs",
        "esbuild lua_editor",
        "esbuild api_docs",
        "esbuild swagger_ui",
        "esbuild lua_format_worker",
        "esbuild js_format_worker"
      ],
      "assets.deploy": [
        "alternera.plugin_assets",
        "tailwind alternera --minify",
        "esbuild alternera --minify",
        "esbuild docs --minify",
        "esbuild lua_editor --minify",
        "esbuild api_docs --minify",
        "esbuild swagger_ui --minify",
        "esbuild lua_format_worker --minify",
        "esbuild js_format_worker --minify",
        "cmd scripts/check_docs_bundle_size.sh",
        "phx.digest"
      ],
      # `credo --strict` runs BEFORE the tests: CI runs it only in the
      # nightly lint job (`.github/workflows/elixir.yml`), not on a PR, so a
      # finding missed here shows the morning after it merged. It checks the
      # uncommitted Elixir files only (`credo.changed`, 0.1 s against 20 s
      # for the tree); the nightly job checks the tree. The tests are
      # `test.changed`, the files that reference the uncommitted changes; CI
      # runs the whole suite.
      precommit: [
        "compile --warnings-as-errors",
        # No file may sit in a dependency cycle with a compile-time edge in
        # it (CI runs the same check); 0.7 s.
        "xref graph --format cycles --label compile-connected --fail-above 0",
        "deps.unlock --unused",
        "format",
        "credo.changed --strict",
        "test.changed"
      ],
      # The system suite runs end-to-end against a live proxy, so start the
      # server first. --setup-network needs sudo for the loopback aliases.
      "test.system": ["cmd ./system_test/run_system_test.sh --setup-network --all"]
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
