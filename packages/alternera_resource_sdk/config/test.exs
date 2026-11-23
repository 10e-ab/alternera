import Config

config :alternera_resource_sdk,
  ecto_repos: [AlterneraProxy.Resource.Repo],
  ash_domains: [AlterneraProxy.Resource.Sample]

# `ash.codegen` writes the sample domain's migrations and snapshots under
# test/fixtures/priv, so the SDK's own priv holds only the tenants stub.
config :alternera_resource_sdk, AlterneraProxy.Resource.Repo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "alternera_resource_sdk_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10,
  priv: "test/fixtures/priv/resource_repo"

config :logger, level: :warning
