# Removes orphaned rows stranded in the catch-all `*_default` partitions of the
# id-range-partitioned telemetry tables.
#
# Background: `performance_metric_snapshots` and `passthrough_stats` are
# range-partitioned by `id`, which is expected to be a time-ordered UUIDv7. Rows
# written with any non-v7 id (a random UUIDv4, a nil-UUID, etc.) decode to a
# garbage timestamp, miss every weekly partition bound, and fall into the
# per-tenant `*_default` partition. Retention (an id/UUIDv7 time-range sweep)
# can never match them, so they accumulate.
#
# The writer bugs are fixed in code; this reclaims the pre-existing residue.
# The orphans are non-v7 rows — already invisible to the app's id-range queries,
# so deleting them loses nothing the UI can show. A legitimately-v7 row is
# reclaimable by the normal retention sweep even if it landed in default, so it
# is intentionally kept.
#
# Usage (run with --no-start so it doesn't try to bind the proxy port alongside
# a running server):
#   mix run --no-start scripts/cleanup_orphaned_default_partition_rows.exs            # dry run
#   mix run --no-start scripts/cleanup_orphaned_default_partition_rows.exs --execute  # delete

require Logger
alias AlterneraProxy.Repo

# Start only the Repo (idempotent if the app is already running).
{:ok, _} = Application.ensure_all_started(:ecto_sql)

case Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
  {:error, reason} ->
    Logger.error("Could not start Repo: #{inspect(reason)}")
    System.halt(1)
end

execute? = "--execute" in System.argv()

# An orphan is any row whose `id` is NOT a time-ordered UUIDv7. The version
# nibble is char 15 of the canonical `xxxxxxxx-xxxx-Vxxx-...` text form; a
# UUIDv7 has '7' there. Targeting `<> '7'` (rather than `= '4'`) also catches
# nil-UUIDs and other non-v7 ids that are equally stranded, while never matching
# a valid v7 row.
orphan_where = "substring(id::text, 15, 1) <> '7'"

tables = ["performance_metric_snapshots", "passthrough_stats"]

# Echo the target DB before any destructive work — `mix run` follows MIX_ENV and
# the dev DB is shared, so make the operator's target unmistakable.
config = Repo.config()
db = config[:database] || "(from DATABASE_URL)"
host = config[:hostname] || config[:socket_dir] || "(from DATABASE_URL)"

IO.puts("Mode:   #{if execute?, do: "EXECUTE (deleting)", else: "DRY RUN (counts only)"}")
IO.puts("Target: #{db} @ #{host}\n")

# Process each table independently so one table's failure doesn't abort the rest.
failed? =
  Enum.reduce(tables, false, fn table, failed? ->
    result =
      with {:ok, %{rows: [[total]]}} <- Repo.query("SELECT count(*) FROM #{table}"),
           {:ok, %{rows: [[orphans]]}} <-
             Repo.query("SELECT count(*) FROM #{table} WHERE #{orphan_where}") do
        IO.puts("#{table}: #{orphans} orphaned (non-v7) of #{total} total")

        if execute? and orphans > 0 do
          case Repo.query("DELETE FROM #{table} WHERE #{orphan_where}") do
            {:ok, %{num_rows: deleted}} ->
              IO.puts("  → deleted #{deleted}")
              :ok

            {:error, reason} ->
              {:error, reason}
          end
        else
          :ok
        end
      end

    case result do
      :ok ->
        failed?

      {:error, reason} ->
        Logger.error("Cleanup failed for #{table}: #{inspect(reason)}")
        IO.puts("#{table}: ERROR — #{inspect(reason)} (skipped)")
        true
    end
  end)

IO.puts("\nDone.#{if execute?, do: "", else: " Re-run with --execute to delete."}")
if failed?, do: System.halt(1)
