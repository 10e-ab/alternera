import Config
config :ash, policies: [show_policy_breakdowns?: true]

# TestServer timeout configuration for large payloads
# Needed for system tests that send 500KB+ bodies
config :test_server,
  # 2 minutes
  dispatch_timeout: 120_000

# Development-specific configuration
# Proxy defaults are in config.exs under :proxy_defaults
config :alternera_proxy,
  # Development runs the Free edition, like a release (config.exs). Start
  # the server with ALTERNERA_PROXY_PRO=true (config/runtime.exs) for the
  # licensable edition, which `pro` below then licenses without a key. Only
  # dev.exs and test.exs set `pro`; a release is licensed by a key entered
  # in the UI instead. Config is evaluated per start, so no recompile is
  # needed to switch.
  pro: true,
  # Test mode exposes test API endpoints - only enable when running system/load tests
  test_mode_enabled: System.get_env("TEST_MODE_ENABLED") == "true",
  # Loopback at both doors in dev: the system tests' TestServer upstreams are
  # CONNECT and forward targets as well as reverse sites' upstreams. An entry
  # without `@both` answers for the reverse door alone
  # (`AlterneraProxy.SsrfAllowlist`).
  ssrf_connect_allowlist: ["localhost@both", "127.0.0.1@both"],
  # Fixed dev-only token for the /health monitoring endpoint (prod reads
  # HEALTH_CHECK_TOKEN in runtime.exs; unset means fail closed)
  health_check_token: "dev-health-token",
  # Operator dashboards on by default in dev (matches old dev_routes behavior)
  live_dashboard_enabled: true,
  oban_dashboard_enabled: true,
  features: %{
    probes_enabled: false,
    scenarios_enabled: false,
    observatory_enabled: System.get_env("OBSERVATORY_ENABLED") == "true",
    workbench_enabled: System.get_env("WORKBENCH_ENABLED") != "false"
  },
  # Observatory runner-script targets — follow whichever ports this
  # BEAM was started with (PORT for Phoenix, ALTERNERA_PROXY_PORT for
  # the proxy) so a 024-worktree Observatory hits its own proxy
  # instead of the main repo's defaults at 8888/4000.
  observatory_proxy_host: System.get_env("OBSERVATORY_PROXY_HOST", "127.0.0.1"),
  observatory_proxy_port: String.to_integer(System.get_env("ALTERNERA_PROXY_PORT") || "8888"),
  observatory_phoenix_host: System.get_env("OBSERVATORY_PHOENIX_HOST", "127.0.0.1"),
  observatory_phoenix_port: String.to_integer(System.get_env("PORT") || "4000"),
  # Enable TLS debug logging in development
  tls: [
    log_level: :debug,
    log_alert: true
  ]

# Configure your database
config :alternera_proxy, AlterneraProxy.Repo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "alternera_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 10,
  # Same reasoning as runtime.exs: wait for a connection rather than drop the checkout
  queue_target: 1_000,
  queue_interval: 5_000

# The resource packages' repo (spec 069): the same database, a small pool of
# its own (`RESOURCE_REPO_POOL_SIZE` in runtime.exs). Started only when the
# licence includes resources and a package is configured.
config :alternera_resource_sdk, AlterneraProxy.Resource.Repo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "alternera_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 5,
  queue_target: 1_000,
  queue_interval: 5_000

# TrafficRepo for high-throughput traffic inserts (synchronous_commit=off)
config :alternera_proxy, AlterneraProxy.TrafficRepo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "alternera_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 20,
  queue_target: 5_000,
  queue_interval: 5_000

# SearchRepo for search queries (separate pool, higher statement_timeout)
# Higher queue_target/interval so checkout waits for a free connection
# instead of failing immediately when all 3 are busy with long queries.
config :alternera_proxy, AlterneraProxy.SearchRepo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "alternera_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 3,
  queue_target: 10_000,
  queue_interval: 30_000

# ObanRepo for background jobs (keeps Oban queries out of app metrics).
#
# The pool has to cover everything Oban does concurrently, not just job bodies:
# the seven queue producers poll on their own timers, `Oban.Met` reports every 5s,
# the Pruner and the 14 crontab entries in runtime.exs fire on theirs, and each
# of the 23 job slots (default: 10, probes: 5, scenarios: 3, pipeline_tests: 2,
# maintenance: 1, observatory: 1, observatory_scheduler: 1) wraps its completion in a
# transaction on THIS repo. At pool_size: 1 all of that serialized behind one
# connection and the losers were dropped at the default 50ms queue_target,
# which is the "Oban.Repo exhausted transaction retries: connection not
# available and request was dropped from queue" error in logs/debug.log.
#
# Note the notifier does NOT come out of this pool — Oban.Notifiers.Postgres
# opens its own connection and parks it on LISTEN forever, so what is
# configured here is what Oban actually gets.
config :alternera_proxy, AlterneraProxy.ObanRepo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "alternera_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  log: false,
  pool_size: 10,
  # Same reasoning as the Repo above: wait for a connection rather than drop
  # the checkout. A dropped Oban checkout loses a cron tick outright.
  queue_target: 1_000,
  queue_interval: 5_000

# For development, we disable any cache and enable
# debugging and code reloading.
#
# The watchers configuration can be used to run external
# watchers to your application. For example, we can use it
# to bundle .js and .css sources.
config :alternera_proxy, AlterneraProxyWeb.Endpoint,
  # Binding to all interfaces to allow Docker access
  http: [
    ip: {0, 0, 0, 0},
    port: String.to_integer(System.get_env("PORT") || "4000"),
    # Reduce Bandit/Thousand Island's in-flight connection drain from the
    # 15s default. During shutdown, Bandit waits this long for open HTTP
    # connections on port 4000 (the Phoenix web UI) to finish before
    # force-closing them. 5s is enough for typical web requests; the
    # proxy's own drain (port 8888) runs separately via HttpProxyServer.
    thousand_island_options: [shutdown_timeout: 5_000]
  ],
  check_origin: false,
  # CODE_RELOADER=false turns off code reloading, the live-reload socket and
  # the other dev-only plugs in AlterneraProxyWeb.Endpoint. The demo
  # environment (alternera-proxy-launch/demo-env) sets it: it mounts this
  # checkout, and a recompile under the running demo shuts the app down.
  code_reloader: System.get_env("CODE_RELOADER") != "false",
  debug_errors: true,
  # secret_key_base is set in config/runtime.exs: SECRET_KEY_BASE if set,
  # otherwise generated per checkout into .dev_secrets/. A literal here
  # would be a signing key shared by every clone of a public repository.
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:alternera_proxy, ~w(--sourcemap=inline --watch)]},
    docs_esbuild: {Esbuild, :install_and_run, [:docs, ~w(--watch)]},
    lua_editor_esbuild: {Esbuild, :install_and_run, [:lua_editor, ~w(--watch)]},
    api_docs_esbuild: {Esbuild, :install_and_run, [:api_docs, ~w(--watch)]},
    swagger_ui_esbuild: {Esbuild, :install_and_run, [:swagger_ui, ~w()]},
    lua_format_worker_esbuild: {Esbuild, :install_and_run, [:lua_format_worker, ~w(--watch)]},
    js_format_worker_esbuild: {Esbuild, :install_and_run, [:js_format_worker, ~w(--watch)]},
    tailwind: {Tailwind, :install_and_run, [:alternera_proxy, ~w(--watch)]}
  ]

# ## SSL Support
#
# In order to use HTTPS in development, a self-signed
# certificate can be generated by running the following
# Mix task:
#
#     mix phx.gen.cert
#
# Run `mix help phx.gen.cert` for more information.
#
# The `http:` config above can be replaced with:
#
#     https: [
#       port: 4001,
#       cipher_suite: :strong,
#       keyfile: "priv/cert/selfsigned_key.pem",
#       certfile: "priv/cert/selfsigned.pem"
#     ],
#
# If desired, both `http:` and `https:` keys can be
# configured to run both http and https servers on
# different ports.

# Watch static and templates for browser reloading. phoenix_live_reload
# watches the whole project root and matches absolute paths, and the
# .claude/worktrees/* checkouts live inside it: unanchored, a save in any
# worktree reloaded every open page of this server. Anchoring on this
# checkout's root keeps the other checkouts out.
live_reload_root = Regex.escape(Path.expand("..", __DIR__))

config :alternera_proxy, AlterneraProxyWeb.Endpoint,
  live_reload: [
    web_console_logger: false,
    patterns: [
      ~r"^#{live_reload_root}/priv/static/(?!uploads/).*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"^#{live_reload_root}/priv/gettext/.*(po)$",
      ~r"^#{live_reload_root}/lib/alternera_proxy_web/(?:controllers|live|components|router)/?.*\.(ex|heex)$"
    ]
  ]

# Enable dev routes for dashboard and mailbox. token_signing_secret is set in
# config/runtime.exs alongside secret_key_base, for the same reason.
config :alternera_proxy, dev_routes: true

# Cookies are scoped by host, not port: two dev instances on localhost
# sharing one session cookie sign each other out. An instance on a port
# other than 4000 (a worktree's server, a preview) therefore names its
# cookie after its port; SESSION_COOKIE_KEY names it outright. Read at
# runtime (`AlterneraProxyWeb.Endpoint.session_options/0`), so no rebuild.
session_cookie_key =
  case {System.get_env("SESSION_COOKIE_KEY", ""), System.get_env("PORT", "4000")} do
    {"", "4000"} -> "_alternera_proxy_key"
    {"", port} -> "_alternera_proxy_key_#{port}"
    {key, _port} -> key
  end

config :alternera_proxy, :session_cookie_key, session_cookie_key

# Configure logger
# File handlers with rotation are configured in application.ex using Erlang's :logger_std_h
config :logger,
  level: :info

# Disable debug.log file handler for performance testing
config :alternera_proxy, :log_rotation, debug: [enabled: true]

# Console configuration
config :logger, :console,
  format: "$metadata[$level] $message\n",
  metadata: [:request_id, :con_id, :ten_id, :exch_id, :trace_id]

# Set a higher stacktrace during development. Avoid configuring such
# in production as building large stacktraces may be expensive.
config :phoenix, :stacktrace_depth, 20

# Initialize plugs at runtime for faster development compilation
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  # Include debug annotations and locations in rendered markup.
  # Changing this configuration will require mix clean and a full recompile.
  debug_heex_annotations: true,
  debug_attributes: true,
  # Enable helpful, but potentially expensive runtime checks
  enable_expensive_runtime_checks: true

# Disable swoosh api client as it is only required for production adapters.
config :swoosh, :api_client, false

# The experimental plugins (Map, Command, JavaScript, Lua 5.4, WebAssembly
# module: `Pipelines.PluginRegistry`) are installed in dev; prod and the
# release config leave them out.
config :alternera_proxy, :experimental_plugins, true

# The plugin host examples, for the Camel step and the experimental Command
# step: EXTERNAL_PLUGINS_EXAMPLE=1 starts,
# for the tenant whose slug EXTERNAL_PLUGINS_TENANT names (default `acme`:
# every host belongs to one tenant), a pool of Camel hosts serving the
# example routes
# (packages/alternera_plugin_camel/plugin_host): one runs always, a second
# starts while the first has 8 calls in flight (`grow_at`) and stops after
# ten idle minutes. And a command host that runs the same program as a
# plain command over MessagePack frames, in a pool of the same size and
# rules. Build the
# host first (`mvn package` in that directory); the SQL Server routes need
# examples/sqlserver/run_local.sh.
camel = Path.expand("../packages/alternera_plugin_camel/plugin_host", __DIR__)

# The orders-sapi host: its routes, SQL and properties live in the
# orders-sapi checkout's camel/ directory (ORDERS_SAPI_DIR, default
# ~/projects/acme/orders-sapi), and its data sources reach the
# acme-test-sql-server container on localhost:1433 with the tenant secret
# ORDERS_DB_PASSWORD. Without that checkout there is no such host.
orders_camel =
  Path.join(
    System.get_env("ORDERS_SAPI_DIR", Path.expand("~/projects/acme/orders-sapi")),
    "camel"
  )

orders_hosts =
  if File.exists?(Path.join(orders_camel, "orders.yaml")) do
    [
      %{
        name: "orders",
        pool: %{min: 1, max: 2},
        root: camel,
        routes: ["file:#{orders_camel}/orders.yaml"],
        properties: "file:#{orders_camel}/orders.properties",
        variables: ["secret.ORDERS_DB_PASSWORD"],
        protocol: :http2,
        reload: :watch,
        # Steps hold the SQL in routes of their own, on the two company
        # databases: #orders_254, #orders_223, or #orders_${header.company}
        # in a toD, checked as the call runs.
        written_routes: %{components: ["sql", "sql-stored"], beans: ["orders_*"]},
        tenant: System.get_env("ORDERS_TENANT", "acme")
      }
    ]
  else
    []
  end

config :alternera_plugin_camel, hosts: orders_hosts

if System.get_env("EXTERNAL_PLUGINS_EXAMPLE") == "1" do
  examples = Path.join(camel, "examples")
  tenant = System.get_env("EXTERNAL_PLUGINS_TENANT", "acme")

  config :alternera_plugin_camel,
    hosts:
      orders_hosts ++
        [
          %{
            name: "camel-example",
            pool: %{min: 1, max: 2},
            root: camel,
            routes: ["file:#{examples}/routes/*.yaml", "file:#{examples}/sqlserver/local.yaml"],
            properties: "file:#{examples}/sqlserver/local.properties",
            # Calls go over each member's loopback HTTP port and are recorded
            # as exchanges of their own.
            protocol: :http2,
            # The editor's Reload, and a reload whenever a route file changes.
            reload: :watch,
            # Steps may hold routes of their own ("written here") that query
            # the erp data source and call the customer routes, and may define
            # pools of their own to the local SQL Server container.
            written_routes: %{
              components: ["sql", "sql-stored", "log"],
              beans: ["erp"],
              calls: ["customer.lookup", "customer.by_tier"],
              bean_types: ["com.zaxxer.hikari.HikariDataSource"],
              jdbc_urls: [
                "jdbc:sqlserver://localhost:14330;database=*;encrypt=true;trustServerCertificate=true"
              ],
              max_pool_size: 2
            },
            tenant: tenant
          }
        ]

  # Any program that speaks the protocol is a command host; this one is
  # the Camel host's JVM, started by hand.
  config :alternera_plugin_command,
    hosts: [
      %{
        name: "command-example",
        pool: %{min: 1, max: 2},
        executable: System.find_executable("java") || "java",
        args: [
          "-cp",
          "#{camel}/target/lib/*",
          "alterneraproxy.pluginhost.PluginHost",
          "--routes",
          "file:#{examples}/routes/*.yaml"
        ],
        cd: camel,
        protocol: :msgpack,
        tenant: tenant
      }
    ]
end
