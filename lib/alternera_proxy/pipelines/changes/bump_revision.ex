defmodule AlterneraProxy.Pipelines.Changes.BumpRevision do
  @moduledoc """
  Moves the pipeline's `revision` on by one on an update that writes it.

  `revision` names one saved state of the pipeline: the proxy stamps it on
  what a pipeline ran (`pipeline_executions.pipeline_revision`,
  `http_exchanges.applied_pipeline_revisions`, a compiled version's
  `pipeline_revisions`), and the version written with the update carries
  it (`Pipeline.Version`, snapshot tracking), so `Pipelines.Revisions` finds
  the definition an old exchange ran with.

  The bump happens in a `before_action`, after every other change of the
  action has run: only when the update changes an attribute does Ash write
  the row and paper_trail write a version (`changeset.context.changed?` is
  computed after the hooks), so a revision is taken exactly when a version
  is. The current revision is read again under a row lock (`FOR UPDATE`,
  inside the update's transaction), as `Editing.RecheckUpdatedAt` does: two
  saves read from the same row would otherwise both write the same next
  revision, and two versions would name it. A failed read is logged and
  fails the update: a save without a revision of its own would leave its
  exchanges pointing at the state before it.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &bump/1)
  end

  defp bump(changeset) do
    if Ash.Changeset.changing_attributes?(changeset) do
      case locked_revision(changeset) do
        {:ok, revision} ->
          Ash.Changeset.force_change_attribute(changeset, :revision, revision + 1)

        {:error, error} ->
          Logger.error(
            "Failed to lock pipeline #{changeset.data.id} to take its next revision: " <>
              inspect(error)
          )

          {:error, error}
      end
    else
      changeset
    end
  end

  defp locked_revision(changeset) do
    id = changeset.data.id

    query =
      changeset.resource
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.select([:id, :revision])
      |> Ash.Query.lock(:for_update)

    # The pipeline's own tenant when the update was given none.
    tenant = changeset.tenant || changeset.data.tenant_id

    case Ash.read(query, authorize?: false, tenant: tenant) do
      {:ok, [%{revision: revision} | _]} when is_integer(revision) -> {:ok, revision}
      # Gone since it was read: the update itself fails on it.
      {:ok, _} -> {:ok, changeset.data.revision || 1}
      {:error, error} -> {:error, error}
    end
  end
end
