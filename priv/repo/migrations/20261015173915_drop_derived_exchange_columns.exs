defmodule AlterneraProxy.Repo.Migrations.DropDerivedExchangeColumns do
  @moduledoc """
  Drops six columns of `http_exchanges` that carried nothing the table did
  not already hold.

  Three were never written and never read: `upgrade_method`,
  `http2_streams_active` and `connection_reused`. They are not attributes of
  `Proxy.HttpExchange` and no snapshot has them.

  Three were copies of another column (equal on every one of the 431k rows
  checked):

    * `pipelines_applied` is `cardinality(applied_pipeline_ids) > 0`
    * `test_executed` is `executed_test_id IS NOT NULL`
    * `user_agent` is the `user-agent` entry of `request_headers`, whose keys
      are stored in the case the client sent them

  The resource now has public calculations of those three names, so the
  search fields, saved searches, filters and the API read them as before.
  The recorder no longer writes them.

  Before dropping, `up` counts the rows whose stored copy differs from its
  calculation and aborts the migration, dropping nothing, if any does: a
  copy that says something its source does not would be lost. On the dev
  database every one of 431k rows agreed.

  The drop is on the partitioned parent, so its ALTER reaches every
  partition; each is a catalogue change, not a rewrite. None of the six has
  an index. It waits at most 10 s for its lock (`lock_timeout`).

  Run it with the application stopped. Code from before this change writes
  the three copies, and its inserts would be refused as poison once they
  are gone; `PartitionMaintenanceWorker` copies a partition through a
  staging table with `INSERT ... SELECT *`, which fails if the columns
  change between the copy out and the copy back.

  `down` adds all six back with their original types and defaults, then
  backfills the three copies from their sources, so a rolled-back table
  reads what it read before. The backfill rewrites every row (an UPDATE over
  the whole table); the three never-written columns come back empty, as
  they were.
  """

  use Ecto.Migration

  # The value each copy's calculation gives, as SQL, for the guard below.
  @derived_user_agent """
  (SELECT kv.value
   FROM jsonb_each_text(COALESCE(request_headers, '{}'::jsonb)) AS kv
   WHERE lower(kv.key) = 'user-agent'
   ORDER BY kv.key COLLATE "C"
   LIMIT 1)
  """

  def up do
    # The drop takes an ACCESS EXCLUSIVE lock on the parent and every
    # partition; waiting for it behind a long search would hold up every
    # recording insert queued behind the drop. Fail instead, and run again.
    execute "SET LOCAL lock_timeout = '10s'"

    # Nothing is dropped while a stored copy says something its calculation
    # would not. A NULL `user_agent` beside a User-Agent header is not
    # counted: the legacy CONNECT path stored NULL there, and the
    # calculation gains the header rather than losing a value.
    execute """
    DO $$
    DECLARE
      pipelines bigint;
      tests bigint;
      agents bigint;
    BEGIN
      SELECT
        count(*) FILTER (WHERE pipelines_applied IS DISTINCT FROM COALESCE(cardinality(applied_pipeline_ids) > 0, false)),
        count(*) FILTER (WHERE COALESCE(test_executed, false) IS DISTINCT FROM (executed_test_id IS NOT NULL)),
        count(*) FILTER (WHERE user_agent IS NOT NULL AND user_agent IS DISTINCT FROM #{@derived_user_agent})
      INTO pipelines, tests, agents
      FROM http_exchanges;

      IF pipelines + tests + agents > 0 THEN
        RAISE EXCEPTION 'http_exchanges: rows whose stored copy differs from its calculation (pipelines_applied: %, test_executed: %, user_agent: %); nothing was dropped', pipelines, tests, agents;
      END IF;
    END
    $$;
    """

    alter table(:http_exchanges) do
      remove :user_agent
      remove :pipelines_applied
      remove :test_executed
      remove :upgrade_method
      remove :http2_streams_active
      remove :connection_reused
    end
  end

  def down do
    alter table(:http_exchanges) do
      add :user_agent, :text
      add :pipelines_applied, :boolean, null: false, default: false
      add :test_executed, :boolean, default: false
      add :upgrade_method, :string, size: 255
      add :http2_streams_active, :integer
      add :connection_reused, :boolean, default: false
    end

    execute """
    UPDATE http_exchanges
    SET pipelines_applied = COALESCE(cardinality(applied_pipeline_ids) > 0, false),
        test_executed = (executed_test_id IS NOT NULL),
        user_agent = #{@derived_user_agent}
    """
  end
end
