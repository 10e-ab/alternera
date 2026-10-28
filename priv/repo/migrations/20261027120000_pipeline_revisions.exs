defmodule AlterneraProxy.Repo.Migrations.PipelineRevisions do
  @moduledoc """
  Adds the pipeline revision and what records it, and rewrites the
  pipelines' versions as snapshots.

    * `pipelines.revision`: which saved state of the pipeline this is,
      1 when created and one more with every save that changes it
      (`Pipelines.Changes.BumpRevision`).
    * `pipeline_executions.pipeline_revision`: the revision the execution's
      pipeline ran at; NULL on the rows recorded before.
    * `http_exchanges.applied_pipeline_revisions`: pipeline id => revision
      of every pipeline that ran on the exchange. Added on the partitioned
      parent, so every partition gets it: jsonb, NOT NULL, default `{}`, a
      catalogue-only change (no table rewrite), and rows recorded before
      read `{}`.

  `Pipeline.Version` now tracks snapshots (every version holds the whole
  definition), and `Pipelines.Revisions` reads a revision from the one
  version that holds it. The versions written before held only the
  attributes their action changed, so each is rewritten as what the
  pipeline was after it: the merge of its changes and every earlier
  version's, in order (`version_inserted_at`, then `id`, the order
  `Pipelines.DeletedNames` reads them in), plus the `revision` it made. The
  create and every update count one revision; a destroy keeps the last one.
  Each pipeline's `revision` is then the number of revisions its versions
  counted, so its latest version names its current revision.

  The column changes are what `mix ash.codegen pipeline_revisions` writes
  for `Pipelines.Pipeline`, `Pipelines.PipelineExecution` and
  `Proxy.HttpExchange`; the rewrite of the versions is hand-written. `down`
  drops the columns and leaves the versions as snapshots: a snapshot
  still holds every attribute a changes-only reader looks for.
  """

  use Ecto.Migration

  def up do
    alter table(:pipelines) do
      add :revision, :bigint, null: false, default: 1
    end

    alter table(:pipeline_executions) do
      add :pipeline_revision, :bigint
    end

    alter table(:http_exchanges) do
      add :applied_pipeline_revisions, :map, null: false, default: %{}
    end

    # A running merge of jsonb objects, for the window below. Dropped again
    # at the end: nothing else uses it.
    execute("""
    CREATE AGGREGATE pipeline_revisions_jsonb_merge(jsonb) (
      SFUNC = jsonb_concat,
      STYPE = jsonb,
      INITCOND = '{}'
    )
    """)

    execute("""
    UPDATE pipelines_versions AS v
    SET changes = s.snapshot
    FROM (
      SELECT
        id,
        pipeline_revisions_jsonb_merge(COALESCE(changes, '{}'::jsonb)) OVER w
          || jsonb_build_object(
               'revision',
               GREATEST(COUNT(*) FILTER (WHERE version_action_type <> 'destroy') OVER w, 1)
             ) AS snapshot
      FROM pipelines_versions
      WINDOW w AS (
        PARTITION BY version_source_id
        ORDER BY version_inserted_at, id
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
      )
    ) AS s
    WHERE v.id = s.id
    """)

    execute("DROP AGGREGATE pipeline_revisions_jsonb_merge(jsonb)")

    execute("""
    UPDATE pipelines AS p
    SET revision = c.revisions
    FROM (
      SELECT version_source_id, COUNT(*) AS revisions
      FROM pipelines_versions
      WHERE version_action_type <> 'destroy'
      GROUP BY version_source_id
    ) AS c
    WHERE c.version_source_id = p.id AND c.revisions > 1
    """)
  end

  def down do
    alter table(:http_exchanges) do
      remove :applied_pipeline_revisions
    end

    alter table(:pipeline_executions) do
      remove :pipeline_revision
    end

    alter table(:pipelines) do
      remove :revision
    end
  end
end
