defmodule AlterneraProxy.Pipelines.Changes.GuardDiscard do
  @moduledoc """
  Discards a `PipelineRelease` only if it is still ready.

  The action's validation reads the row as the caller loaded it. An Activate
  committing after that read would lose its row from the release log, so the
  transaction takes the release lock (`ApplyRelease.lock/1`) and reads the
  row again.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Pipelines.Changes.ApplyRelease

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      %{id: id, tenant_id: tenant_id} = changeset.data

      with :ok <- ApplyRelease.lock(tenant_id),
           :ok <- ApplyRelease.still_ready(id) do
        changeset
      else
        {:error, error} ->
          Logger.warning("Refused to discard release #{id}: #{inspect(error)}")
          Ash.Changeset.add_error(changeset, message: "an activated release cannot be deleted")
      end
    end)
  end
end
