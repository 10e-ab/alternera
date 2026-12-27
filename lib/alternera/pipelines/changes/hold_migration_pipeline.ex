defmodule Alternera.Pipelines.Changes.HoldMigrationPipeline do
  @moduledoc """
  Makes a change of what the tenant's migrations hold (`MigrationUnit.holds/1`)
  reach traffic, once it is committed: every node's lists are read again, and
  the compiled sets, Live's and each environment's, are replaced, since they
  were built with the pipeline in or out (`Releases.follow_compiled/1`,
  `EnvironmentCompiles.follow_holds/1`).
  """
  use Ash.Resource.Change

  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Releases

  @impl true
  def change(changeset, _opts, _context) do
    # Read before the write; an unread one counts as a change.
    changeset
    |> Ash.Changeset.before_transaction(fn changeset ->
      Ash.Changeset.put_context(changeset, :holds_before, holds(changeset))
    end)
    |> Ash.Changeset.after_transaction(fn
      changeset, {:ok, _record} = result ->
        tenant_id = tenant_id(changeset)
        before = changeset.context[:holds_before]

        if before == :error or before != holds(changeset) do
          ClearCacheAfterChange.announce(tenant_id)
          Releases.follow_compiled(tenant_id)
          EnvironmentCompiles.follow_holds(tenant_id)
        end

        result

      _changeset, error ->
        error
    end)
  end

  defp holds(changeset), do: MigrationUnit.holds(tenant_id(changeset))

  defp tenant_id(changeset), do: to_string(changeset.tenant || changeset.data.tenant_id)
end
