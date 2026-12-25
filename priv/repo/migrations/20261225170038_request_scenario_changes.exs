defmodule Alternera.Repo.Migrations.RequestScenarioChanges do
  @moduledoc """
  A request's `checks` (what checks each line of "What should happen")
  become its `scenario_changes` (the scenarios it adds to, rewords in and
  removes from its spec, each with what proves it), and a spec scenario's
  versions can name the request that brought a change.

  Each check with a test, a note or a verdict becomes a scenario the
  request adds, not placed under a feature yet: the line as its sentence,
  the check's tests, and as its note the verdict (first) and the note. A
  check with none of the three said nothing and is left out, as are its
  `holds`, `version` and `by`. Going down brings the column back empty:
  the checks are not rebuilt.
  """

  use Ecto.Migration

  def up do
    alter table(:spec_scenarios_versions) do
      add :request_id, :uuid
      add :request_name, :text
    end

    alter table(:intakes) do
      add :scenario_changes, {:array, :map}, null: false, default: []
    end

    execute("""
    UPDATE intakes SET scenario_changes = COALESCE(
      (
        SELECT array_agg(
                 jsonb_strip_nulls(
                   jsonb_build_object(
                     'id', gen_random_uuid()::text,
                     'kind', 'added',
                     'text', left(btrim(c->>'line'), 2000),
                     'given', '[]'::jsonb,
                     'then', '[]'::jsonb,
                     'test_ids',
                     CASE WHEN jsonb_typeof(c->'test_ids') = 'array'
                          THEN c->'test_ids' ELSE '[]'::jsonb END,
                     'note',
                     NULLIF(
                       left(
                         concat_ws(
                           E'\\n',
                           NULLIF(btrim(c->>'verdict'), ''),
                           NULLIF(btrim(c->>'note'), '')
                         ),
                         4000
                       ),
                       ''
                     )
                   )
                 )
                 ORDER BY ord
               )
        FROM unnest(checks) WITH ORDINALITY AS t(c, ord)
        WHERE COALESCE(btrim(c->>'line'), '') <> ''
          AND (
            (jsonb_typeof(c->'test_ids') = 'array' AND jsonb_array_length(c->'test_ids') > 0)
            OR COALESCE(btrim(c->>'note'), '') <> ''
            OR COALESCE(btrim(c->>'verdict'), '') <> ''
          )
      ),
      ARRAY[]::jsonb[]
    )
    WHERE cardinality(checks) > 0
    """)

    alter table(:intakes) do
      remove :checks
    end
  end

  def down do
    alter table(:intakes) do
      add :checks, {:array, :map}, null: false, default: []
      remove :scenario_changes
    end

    alter table(:spec_scenarios_versions) do
      remove :request_name
      remove :request_id
    end
  end
end
