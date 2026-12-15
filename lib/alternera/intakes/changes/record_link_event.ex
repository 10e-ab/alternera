defmodule Alternera.Intakes.Changes.RecordLinkEvent do
  @moduledoc """
  Adds the link's `:linked` or `:unlinked` entry to its intake's history,
  in the same transaction, as the system actor. An import
  (`context: %{import: true}`, `ExportImport.IntakeRecords`) records
  none: it brings the history it had.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.IntakeEvent

  @impl true
  def change(%{context: %{import: true}} = changeset, _opts, _context), do: changeset

  def change(changeset, opts, context) do
    kind = Keyword.fetch!(opts, :kind)

    actor_id =
      case ActorRoles.user_id(context.actor) do
        {:ok, id} -> id
        :error -> nil
      end

    Ash.Changeset.after_action(changeset, fn _changeset, link ->
      attrs = %{
        intake_id: link.intake_id,
        kind: kind,
        actor_id: actor_id,
        details: %{
          "kind" => to_string(link.kind),
          "target_id" => link.target_id,
          "name" => link.target_name,
          "via" => to_string(link.via)
        }
      }

      case Ash.create(IntakeEvent, attrs,
             actor: Alternera.SystemActor.new(),
             tenant: link.tenant_id
           ) do
        {:ok, _event} ->
          {:ok, link}

        {:error, error} ->
          Logger.error("Intake: failed to record #{kind} of link #{link.id}: #{inspect(error)}")
          {:error, error}
      end
    end)
  end
end
