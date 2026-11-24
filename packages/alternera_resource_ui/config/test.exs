import Config

config :alternera_resource_sdk,
  ecto_repos: [AlterneraProxy.Resource.Repo],
  ash_domains: [AlterneraProxy.Resource.UISample]

config :alternera_resource_sdk, AlterneraProxy.Resource.Repo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "alternera_resource_ui_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10,
  priv: "test/support/priv/resource_repo"

config :logger, level: :warning
