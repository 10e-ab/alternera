defmodule Alternera.Repo.Migrations.RenameProxyUsersToClients do
  @moduledoc """
  A proxy user is a client: the party whose traffic goes through Alternera
  (docs/CLIENTS_NAMING.md).

  Tables and columns are renamed, not rebuilt, so no row is rewritten and
  no foreign key is validated again; a column renamed on a partitioned
  table (`http_exchanges`, `inbound_connections`) is renamed on its
  partitions with it. Postgres keeps the names of a renamed table's
  indexes and constraints, so each is renamed to what the resources'
  snapshots expect.

  A trigger's column is `as_client_id`: the client its runs are made as,
  the name the step setting has.
  """

  use Ecto.Migration

  @tables [
    {:proxy_users, :clients},
    {:proxy_user_api_keys, :client_api_keys},
    {:proxy_user_jwt_subjects, :client_jwt_subjects}
  ]

  # {table (its new name), old column, new column}
  @columns [
    {:client_api_keys, :proxy_user_id, :client_id},
    {:client_jwt_subjects, :proxy_user_id, :client_id},
    {:proxy_client_certificates, :proxy_user_id, :client_id},
    {:proxy_ip_addresses, :proxy_user_id, :client_id},
    {:inbound_connections, :proxy_user_id, :client_id},
    {:http_exchanges, :proxy_user_id, :client_id},
    {:pipeline_triggers, :proxy_user_id, :as_client_id},
    {:pipelines, :access_proxy_users, :access_clients}
  ]

  @indexes [
    {"proxy_users_pkey", "clients_pkey"},
    {"proxy_users_tenant_id_index", "clients_tenant_id_index"},
    {"proxy_users_unique_display_name_index", "clients_unique_display_name_index"},
    {"proxy_users_username_index", "clients_username_index"},
    {"proxy_user_api_keys_pkey", "client_api_keys_pkey"},
    {"proxy_user_api_keys_unique_key_hash_index", "client_api_keys_unique_key_hash_index"},
    {"proxy_user_jwt_subjects_pkey", "client_jwt_subjects_pkey"},
    {"proxy_user_jwt_subjects_unique_subject_index", "client_jwt_subjects_unique_subject_index"},
    {"proxy_ip_addresses_proxy_user_id_index", "proxy_ip_addresses_client_id_index"}
  ]

  # {table (its new name), old constraint, new constraint}
  @foreign_keys [
    {:clients, "proxy_users_tenant_id_fkey", "clients_tenant_id_fkey"},
    {:clients, "proxy_users_environment_id_fkey", "clients_environment_id_fkey"},
    {:clients, "proxy_users_usage_plan_id_fkey", "clients_usage_plan_id_fkey"},
    {:client_api_keys, "proxy_user_api_keys_tenant_id_fkey", "client_api_keys_tenant_id_fkey"},
    {:client_api_keys, "proxy_user_api_keys_proxy_user_id_fkey",
     "client_api_keys_client_id_fkey"},
    {:client_jwt_subjects, "proxy_user_jwt_subjects_tenant_id_fkey",
     "client_jwt_subjects_tenant_id_fkey"},
    {:client_jwt_subjects, "proxy_user_jwt_subjects_trusted_issuer_id_fkey",
     "client_jwt_subjects_trusted_issuer_id_fkey"},
    {:client_jwt_subjects, "proxy_user_jwt_subjects_proxy_user_id_fkey",
     "client_jwt_subjects_client_id_fkey"},
    {:proxy_client_certificates, "proxy_client_certificates_proxy_user_id_fkey",
     "proxy_client_certificates_client_id_fkey"},
    {:proxy_ip_addresses, "proxy_ip_addresses_proxy_user_id_fkey",
     "proxy_ip_addresses_client_id_fkey"},
    {:pipeline_triggers, "pipeline_triggers_proxy_user_id_fkey",
     "pipeline_triggers_as_client_id_fkey"}
  ]

  # What a NOT NULL constraint's name starts with (Postgres 18 names them,
  # `<table>_<column>_not_null`; before it there is none to rename).
  @not_null [
    {:clients, "proxy_users_", "clients_"},
    {:client_api_keys, "proxy_user_api_keys_proxy_user_id_", "client_api_keys_client_id_"},
    {:client_api_keys, "proxy_user_api_keys_", "client_api_keys_"},
    {:client_jwt_subjects, "proxy_user_jwt_subjects_proxy_user_id_",
     "client_jwt_subjects_client_id_"},
    {:client_jwt_subjects, "proxy_user_jwt_subjects_", "client_jwt_subjects_"},
    {:proxy_ip_addresses, "proxy_ip_addresses_proxy_user_id_", "proxy_ip_addresses_client_id_"},
    {:pipeline_triggers, "pipeline_triggers_proxy_user_id_", "pipeline_triggers_as_client_id_"},
    {:pipelines, "pipelines_access_proxy_users_", "pipelines_access_clients_"}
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
