defmodule AlterneraProxy.Repo.Migrations.TriggerModeSource do
  @moduledoc """
  A trigger that runs once per message is a `source` trigger. The rename
  of schedules to triggers (`PipelineTriggers`) first called that mode
  `message`, and a database that ran it then holds `message` in
  `pipeline_triggers.mode` and in releases' `pinned_triggers`; this renames
  them. Where the rename wrote `source` already it changes nothing.

  Written by hand: it changes data, not the schema.
  """

  use Ecto.Migration

  def up do
    execute "UPDATE pipeline_triggers SET mode = 'source' WHERE mode = 'message'"
    execute pinned_modes("message", "source")
  end

  # Nothing to undo: a database that never held `message` would get it.
  def down, do: :ok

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
