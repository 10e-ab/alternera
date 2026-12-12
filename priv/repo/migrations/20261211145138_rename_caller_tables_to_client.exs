defmodule Alternera.Repo.Migrations.RenameCallerTablesToClient do
  @moduledoc """
  What was recorded and counted of "the caller" is the client's: the
  reference usage is counted by (`client_ref`), the name recorded with an
  exchange or an execution, and the keys that sign the tokens Alternera
  issues (docs/CLIENTS_NAMING.md).

  Tables and columns are renamed, not rebuilt, so no row is rewritten; a
  column renamed on a partitioned table (`http_exchanges`,
  `pipeline_executions`) is renamed on its partitions with it. Postgres
  keeps the names of a renamed table's indexes and constraints, so each is
  renamed to what the resources' snapshots expect.
  """

  use Ecto.Migration

  @tables [
    {:caller_quota_usage, :client_quota_usage},
    {:caller_signing_keys, :token_signing_keys}
  ]

  # {table (its new name), old column, new column}
  @columns [
    {:client_quota_usage, :caller_key, :client_ref},
    {:http_exchanges, :caller_key, :client_ref},
    {:http_exchanges, :caller_name, :client_name},
    {:pipeline_executions, :caller_key, :client_ref},
    {:pipeline_executions, :caller_name, :client_name}
  ]

  @indexes [
    {"caller_quota_usage_pkey", "client_quota_usage_pkey"},
    {"caller_quota_usage_window_start_index", "client_quota_usage_window_start_index"},
    {"caller_signing_keys_pkey", "token_signing_keys_pkey"},
    {"caller_signing_keys_one_active_index", "token_signing_keys_one_active_index"}
  ]

  # {table (its new name), old constraint, new constraint}
  @foreign_keys [
    {:client_quota_usage, "caller_quota_usage_tenant_id_fkey",
     "client_quota_usage_tenant_id_fkey"},
    {:token_signing_keys, "caller_signing_keys_tenant_id_fkey",
     "token_signing_keys_tenant_id_fkey"}
  ]

  # What a NOT NULL constraint's name starts with (Postgres 18 names them,
  # `<table>_<column>_not_null`; before it there is none to rename).
  @not_null [
    {:client_quota_usage, "caller_quota_usage_caller_key_", "client_quota_usage_client_ref_"},
    {:client_quota_usage, "caller_quota_usage_", "client_quota_usage_"},
    {:token_signing_keys, "caller_signing_keys_", "token_signing_keys_"}
  ]

  def up do
    for {old, new} <- @tables, do: rename(table(old), to: table(new))
    for {table, old, new} <- @columns, do: rename(table(table), old, to: new)
    for {old, new} <- @indexes, do: execute("ALTER INDEX #{old} RENAME TO #{new}")

    for {table, old, new} <- @foreign_keys,
        do: execute("ALTER TABLE #{table} RENAME CONSTRAINT #{old} TO #{new}")

    for {table, old, new} <- @not_null, do: rename_not_null(table, old, new)
  end

  def down do
    for {table, old, new} <- Enum.reverse(@not_null), do: rename_not_null(table, new, old)

    for {table, old, new} <- @foreign_keys,
        do: execute("ALTER TABLE #{table} RENAME CONSTRAINT #{new} TO #{old}")

    for {old, new} <- @indexes, do: execute("ALTER INDEX #{new} RENAME TO #{old}")
    for {table, old, new} <- @columns, do: rename(table(table), new, to: old)
    for {old, new} <- @tables, do: rename(table(new), to: table(old))
  end

  defp rename_not_null(table, from, to) do
    execute """
    DO $$
    DECLARE found record;
    BEGIN
      FOR found IN
        SELECT conname FROM pg_constraint
        WHERE conrelid = '#{table}'::regclass AND contype = 'n'
          AND left(conname, #{String.length(from)}) = '#{from}'
      LOOP
        EXECUTE format('ALTER TABLE #{table} RENAME CONSTRAINT %I TO %I',
                       found.conname, '#{to}' || substr(found.conname, #{String.length(from) + 1}));
      END LOOP;
    END $$;
    """
  end
end
