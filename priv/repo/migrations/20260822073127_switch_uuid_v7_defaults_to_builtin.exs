defmodule AlterneraProxy.Repo.Migrations.SwitchUuidV7DefaultsToBuiltin do
  @moduledoc """
  Snapshot-sync no-op: reconciles the Ash snapshots with the live schema.

  Every partitioned traffic table has used PostgreSQL 18's native `uuidv7()`
  default since `20260321170634_switch_traffic_tables_to_native_uuidv7` (which
  also DROPPED Ash's `uuid_generate_v7()` helper), but `Repo.min_pg_version`
  stayed at 16 so `mix ash.codegen` kept recording the dropped function as the
  snapshot default. With `min_pg_version` now 18 codegen emits `uuidv7()`; the
  ten refreshed snapshots carry that, and the database already matches.

  Generated with `mix ash.codegen switch_uuid_v7_defaults_to_builtin`, then
  both bodies replaced with no-ops: the generated `up` (`modify :id` — which
  also re-issues `ALTER COLUMN … TYPE`, refused on a partition-key column) and
  a plain `SET DEFAULT` alike would take an ACCESS EXCLUSIVE lock on every
  partition of all ten trees (~1,100 relations in one transaction) to change
  nothing; the generated `down` restored `uuid_generate_v7()`, which no longer
  exists. Same pattern as `20260711181907_sync_uuid_v7_primary_keys`.
  """

  use Ecto.Migration

  def up do
    :ok
  end

  def down do
    :ok
  end
end
