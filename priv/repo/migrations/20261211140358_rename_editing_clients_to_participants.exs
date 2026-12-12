defmodule Alternera.Repo.Migrations.RenameEditingClientsToParticipants do
  @moduledoc """
  Who is in an editing or review session is a participant: "client" names
  the party whose traffic goes through Alternera (docs/CLIENTS_NAMING.md).

  The table is renamed, not rebuilt, so none of its rows is rewritten and
  nothing is validated again. Postgres keeps the names of a renamed
  table's indexes and constraints, so each is renamed to what the
  resource's snapshot expects.

  A draft's change log (`editing_drafts.log`) says of each entry what kind
  of participant made it, under a key that is renamed with the rest: a
  draft open across this migration keeps showing an agent's changes as an
  agent's.
  """

  use Ecto.Migration

  def up do
    rename table(:editing_clients), to: table(:editing_participants)
    rename table(:editing_participants), :client_id, to: :participant_id
    rename table(:editing_participants), :client_kind, to: :participant_kind

    execute "ALTER INDEX editing_clients_pkey RENAME TO editing_participants_pkey"

    execute "ALTER INDEX editing_clients_unique_client_index " <>
              "RENAME TO editing_participants_unique_participant_index"

    execute "ALTER TABLE editing_participants RENAME CONSTRAINT " <>
              "editing_clients_tenant_id_fkey TO editing_participants_tenant_id_fkey"

    rename_log_key("client_kind", "participant_kind")
  end

  def down do
    rename_log_key("participant_kind", "client_kind")

    execute "ALTER TABLE editing_participants RENAME CONSTRAINT " <>
              "editing_participants_tenant_id_fkey TO editing_clients_tenant_id_fkey"

    execute "ALTER INDEX editing_participants_unique_participant_index " <>
              "RENAME TO editing_clients_unique_client_index"

    execute "ALTER INDEX editing_participants_pkey RENAME TO editing_clients_pkey"

    rename table(:editing_participants), :participant_kind, to: :client_kind
    rename table(:editing_participants), :participant_id, to: :client_id
    rename table(:editing_participants), to: table(:editing_clients)
  end

  # `log` is `jsonb[]`: each entry that has `from` gets it as `to`, in place.
  defp rename_log_key(from, to) do
    execute """
    UPDATE editing_drafts AS draft
    SET log = (
      SELECT array_agg(
               CASE
                 WHEN entry ? '#{from}'
                 THEN (entry - '#{from}') || jsonb_build_object('#{to}', entry -> '#{from}')
                 ELSE entry
               END
               ORDER BY position
             )
      FROM unnest(draft.log) WITH ORDINALITY AS logged(entry, position)
    )
    WHERE EXISTS (SELECT 1 FROM unnest(draft.log) AS entry WHERE entry ? '#{from}')
    """
  end
end
