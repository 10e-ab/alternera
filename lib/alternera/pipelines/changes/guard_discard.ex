defmodule Alternera.Pipelines.Changes.GuardDiscard do
  @moduledoc """
  Discards a `PipelineRelease` only if it is still ready and was never made
  live in a named environment (`Pipelines.EnvironmentReleases`): its
  activations go with it, so the environment would fall back to an older
  set nobody chose.

  The action's validation reads the row as the caller loaded it. An Activate
  committing after that read would lose its row from the release log, so the
  transaction takes the release lock (`ApplyRelease.lock/1`) and reads the
  row again, and whether an environment's activation names it (activations
  are recorded under the same lock).
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Pipelines.Changes.ApplyRelease
  alias Alternera.Pipelines.EnvironmentReleases

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      %{id: id, tenant_id: tenant_id} = changeset.data

      with :ok <- ApplyRelease.lock(tenant_id),
           :ok <- ApplyRelease.still_ready(id),
           :ok <- EnvironmentReleases.never_live(id) do
        changeset
      else
        {:error, :live_in_environment} ->
          Logger.warning("Refused to discard release #{id}: it is live in an environment")

          Ash.Changeset.add_error(changeset,
            message: "a release made live in an environment cannot be deleted"
          )

        {:error, error} ->
          Logger.warning("Refused to discard release #{id}: #{inspect(error)}")
          Ash.Changeset.add_error(changeset, message: "an activated release cannot be deleted")
      end
    end)
  end
end
