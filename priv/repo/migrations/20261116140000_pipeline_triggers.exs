defmodule AlterneraProxy.Repo.Migrations.PipelineTriggers do
  @moduledoc """
  Pipeline schedules become triggers: the tables, their keys and the
  columns that name them are renamed, and a trigger that consumed messages
  (`mode` `consume`) is a `source` trigger. A release's pinned schedules
  are its pinned triggers, their stored modes renamed the same way.
  The assistant context overrides of the five trigger tools and the
  tenant setting tool (`tool:<name>`) follow the tools' new names.
  Written by hand: `mix ash.codegen` would drop the tables and create new
  ones.

  Upgrade every node together: a node still running the old code reads
  tables that are gone (its coordinator logs the failed read every 15 s and
  starts nothing) and would not load a `source` mode, so no trigger runs
  on it until it is upgraded.
  """

  use Ecto.Migration

  def up do
    rename table(:pipeline_schedules), to: table(:pipeline_triggers)
    rename table(:pipeline_schedule_states), to: table(:pipeline_trigger_states)
    rename table(:pipeline_trigger_states), :schedule_id, to: :trigger_id

    execute rename_constraints("pipeline_triggers", "pipeline_schedules", "pipeline_triggers")

    execute rename_constraints(
              "pipeline_trigger_states",
              "pipeline_schedule_states",
              "pipeline_trigger_states"
            )

    execute rename_constraints("pipeline_trigger_states", "schedule_id", "trigger_id")

    execute "ALTER INDEX pipeline_schedules_unique_name_index RENAME TO pipeline_triggers_unique_name_index"

    rename table(:tenants), :max_scheduled_runs, to: :max_trigger_runs
    rename table(:pipeline_releases), :pinned_schedules, to: :pinned_triggers

    execute "UPDATE pipeline_triggers SET mode = 'source' WHERE mode = 'consume'"
    execute pinned_modes("consume", "source")
    for sql <- override_parts(renamed_tools()), do: execute(sql)
  end

  def down do
    for sql <- override_parts(Enum.map(renamed_tools(), fn {from, to} -> {to, from} end)),
        do: execute(sql)

    execute pinned_modes("source", "consume")
    execute "UPDATE pipeline_triggers SET mode = 'consume' WHERE mode = 'source'"

    rename table(:pipeline_releases), :pinned_triggers, to: :pinned_schedules
    rename table(:tenants), :max_trigger_runs, to: :max_scheduled_runs

    execute "ALTER INDEX pipeline_triggers_unique_name_index RENAME TO pipeline_schedules_unique_name_index"

    execute rename_constraints("pipeline_trigger_states", "trigger_id", "schedule_id")

    execute rename_constraints(
              "pipeline_trigger_states",
              "pipeline_trigger_states",
              "pipeline_schedule_states"
            )

    execute rename_constraints("pipeline_triggers", "pipeline_triggers", "pipeline_schedules")

    rename table(:pipeline_trigger_states), :trigger_id, to: :schedule_id
    rename table(:pipeline_trigger_states), to: table(:pipeline_schedule_states)
    rename table(:pipeline_triggers), to: table(:pipeline_schedules)
  end

  # Every constraint of `table` whose name holds `from`, the primary and
  # foreign keys and PostgreSQL's named NOT NULL constraints alike, renamed
  # with `to` in its place.
  defp rename_constraints(table, from, to) do
    """
    DO $$
    DECLARE c record;
    BEGIN
      FOR c IN SELECT conname FROM pg_constraint
                WHERE conrelid = '#{table}'::regclass AND position('#{from}' in conname) > 0
      LOOP
        EXECUTE format('ALTER TABLE #{table} RENAME CONSTRAINT %I TO %I',
                       c.conname, replace(c.conname, '#{from}', '#{to}'));
      END LOOP;
    END $$
    """
  end

  defp renamed_tools do
    [
      {"list_pipeline_schedules", "list_pipeline_triggers"},
      {"get_pipeline_schedule", "get_pipeline_trigger"},
      {"save_pipeline_schedule", "save_pipeline_trigger"},
      {"delete_pipeline_schedule", "delete_pipeline_trigger"},
      {"run_pipeline_schedule_now", "run_pipeline_trigger_now"},
      {"update_tenant_schedules", "update_tenant_triggers"}
    ]
  end

  defp override_parts(pairs) do
    Enum.map(pairs, fn {from, to} ->
      "UPDATE assistant_context_overrides SET part = 'tool:#{to}' WHERE part = 'tool:#{from}'"
    end)
  end

  # A release pins a list of trigger documents per pipeline id, each stored
  # whole: their `mode` is renamed in place, in their order. A value that is
  # not a list is left as it is.
  defp pinned_modes(from, to) do
    """
    UPDATE pipeline_releases
       SET pinned_triggers = (
             SELECT jsonb_object_agg(
                      pipeline_id,
                      CASE WHEN jsonb_typeof(docs) = 'array' THEN
                        (SELECT coalesce(jsonb_agg(
                                  CASE WHEN doc->>'mode' = '#{from}'
                                       THEN jsonb_set(doc, '{mode}', '"#{to}"')
                                       ELSE doc END
                                  ORDER BY position), '[]'::jsonb)
                           FROM jsonb_array_elements(docs) WITH ORDINALITY AS d(doc, position))
                      ELSE docs END)
               FROM jsonb_each(pinned_triggers) AS each(pipeline_id, docs))
     WHERE jsonb_typeof(pinned_triggers) = 'object' AND pinned_triggers <> '{}'::jsonb
    """
  end
end
