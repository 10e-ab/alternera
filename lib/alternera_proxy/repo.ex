defmodule AlterneraProxy.Repo do
  use AshPostgres.Repo,
    otp_app: :alternera_proxy

  @impl true
  def installed_extensions do
    # Add extensions here, and the migration generator will install them.
    ["ash-functions", "citext"]
  end

  # Don't open unnecessary transactions
  # will default to `false` in 4.0
  @impl true
  def prefer_transaction? do
    false
  end

  # 18 is load-bearing: the partitioned traffic tables use the native
  # `uuidv7()` default (20260321170634 dropped Ash's `uuid_generate_v7()`),
  # and AshPostgres's `use_builtin_uuidv7_function?/0` keys off this version
  # so codegen emits `uuidv7()` for `uuid_v7_primary_key` columns instead of
  # the dropped function.
  #
  # Runtime side effect (deliberate, since 2026-08-22): AshPostgres gates
  # `merge_upsert?` on `>= 17`, so every `upsert? true` action
  # (`Accounts.Notification :create`, `Monitoring.InstanceRegistry
  # :heartbeat`) now renders `MERGE … WHEN MATCHED/NOT MATCHED` instead of
  # `INSERT … ON CONFLICT`. Results are identical except under a true
  # insert race on a not-yet-existing key, where MERGE raises a unique
  # violation instead of retrying; both writers here are effectively
  # single-writer per key. `config :ash_postgres, upsert_with_merge?: false`
  # restores the ON CONFLICT path if that ever changes.
  @impl true
  def min_pg_version do
    %Version{major: 18, minor: 0, patch: 0}
  end
end
