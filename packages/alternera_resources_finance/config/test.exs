import Config

config :alternera_resource_sdk, AlterneraProxy.Resource.Repo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "alternera_resources_finance_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :logger, level: :warning
