defmodule AlterneraProxy.Repo.Migrations.IdPipelineSteps do
  @moduledoc """
  Gives every stored pipeline step a step id, `id`, by the rule a write
  applies (`AlterneraProxy.Pipelines.Step.assign_ids/2`): each step without
  one (no `id` key, or one that is not a string or is blank), in step
  order, gets `<plugin>-<n>`, `n` the smallest positive number for which no
  step of the pipeline has that id yet. Counted per plugin, so a pipeline
  of `[rewrite, transform, transform]` becomes `rewrite-1, transform-1,
  transform-2`. A step that has an id keeps it, and its id is never given
  to another. A plugin id that is not a slug is made one first
  (lowercase, every run of other characters as `-`, leading `-` dropped,
  at most 54 characters, `step` when nothing is left), as the rule does.
  An entry that is not an object, or names no plugin, is kept as it is.

  Only `pipelines.steps` is touched. Pipeline versions keep the steps as
  they were recorded (readers show `<plugin>-<position>` for a step without
  an id), and compiled versions are kept: they run as before, their
  executions record no step ids until the tenant compiles again.

  `down` removes `id` and `description` from every step.

  Written by hand: no resource attribute changed, so `mix ash.codegen` has
  nothing to generate.
  """

  use Ecto.Migration

  def up do
    execute """
    WITH steps AS (
      SELECT p.id, e.step, e.ord,
             #{base("e.step ->> 'plugin'")} AS base,
             COALESCE(jsonb_typeof(e.step -> 'id') = 'string'
                      AND btrim(e.step ->> 'id') <> '', false) AS with_id
        FROM pipelines p
        CROSS JOIN LATERAL jsonb_array_elements(p.steps) WITH ORDINALITY AS e(step, ord)
       WHERE jsonb_typeof(p.steps) = 'array'
    ),
    without_id AS (
      SELECT id, ord, base,
             row_number() OVER (PARTITION BY id, base ORDER BY ord) AS k
        FROM steps
       WHERE NOT with_id
         AND jsonb_typeof(step) = 'object'
         AND jsonb_typeof(step -> 'plugin') = 'string'
         AND step ->> 'plugin' <> ''
    ),
    taken AS (
      SELECT id, btrim(step ->> 'id') AS step_id FROM steps WHERE with_id
    ),
    free AS (
      SELECT g.id, g.base, g.n,
             row_number() OVER (PARTITION BY g.id, g.base ORDER BY g.n) AS k
        FROM (
          SELECT u.id, u.base, n
            FROM (SELECT id, base, count(*) AS c FROM without_id GROUP BY id, base) u
            CROSS JOIN LATERAL generate_series(
              1, (u.c + (SELECT count(*) FROM taken t WHERE t.id = u.id))::int
            ) AS n
           WHERE NOT EXISTS (
             SELECT 1 FROM taken t WHERE t.id = u.id AND t.step_id = u.base || '-' || n
           )
        ) g
    )
    UPDATE pipelines p SET steps = (
      SELECT jsonb_agg(
               CASE WHEN f.n IS NULL THEN s.step
                    ELSE s.step || jsonb_build_object('id', s.base || '-' || f.n)
               END ORDER BY s.ord)
        FROM steps s
        LEFT JOIN without_id u ON u.id = s.id AND u.ord = s.ord
        LEFT JOIN free f ON f.id = u.id AND f.base = u.base AND f.k = u.k
       WHERE s.id = p.id
    )
    WHERE p.id IN (SELECT id FROM without_id)
    """
  end

  def down do
    execute """
    UPDATE pipelines p SET steps = (
      SELECT jsonb_agg(
               CASE WHEN jsonb_typeof(e.step) = 'object' THEN e.step - 'id' - 'description'
                    ELSE e.step END
               ORDER BY e.ord)
        FROM jsonb_array_elements(p.steps) WITH ORDINALITY AS e(step, ord)
    )
    WHERE jsonb_typeof(p.steps) = 'array'
      AND EXISTS (
        SELECT 1 FROM jsonb_array_elements(p.steps) AS e(step)
         WHERE jsonb_typeof(e.step) = 'object' AND (e.step ? 'id' OR e.step ? 'description')
      )
    """
  end

  # `Step.default_id/2`'s base: the plugin id as a slug.
  defp base(plugin) do
    "COALESCE(NULLIF(left(regexp_replace(regexp_replace(lower(#{plugin}), " <>
      "'[^a-z0-9-]+', '-', 'g'), '^-+', ''), 54), ''), 'step')"
  end
end
