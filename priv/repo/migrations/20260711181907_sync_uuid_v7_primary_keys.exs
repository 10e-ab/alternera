defmodule AlterneraProxy.Repo.Migrations.SyncUuidV7PrimaryKeys do
  @moduledoc """
  Snapshot-sync no-op for switching the ten partitioned traffic resources
  from `uuid_primary_key` (UUIDv4) to `uuid_v7_primary_key`.

  The generated version of this migration wanted to set each table's id
  default to `uuid_generate_v7()` — but that ash_postgres helper function was
  DROPPED by `20260321170634_switch_traffic_tables_to_native_uuidv7`, which
  already set every traffic table's default to PostgreSQL 18's native
  `uuidv7()`. The database is therefore already in the desired state; running
  the generated ALTERs would fail on the missing function.

  The real change is Elixir-side: Ash now generates version-7 ids on
  `Ash.create` paths (the ids are the physical partition keys — RANGE (id)
  with UUIDv7-derived bounds — so a v4 id is unplaceable and permanently
  strands the row in the default partition).

  Same pattern as `20260426175658_add_multitenancy_to_additional_resources`.
  """

  use Ecto.Migration

  def up do
    :ok
  end

  def down do
    :ok
  end
end
