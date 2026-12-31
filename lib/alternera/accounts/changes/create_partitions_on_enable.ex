defmodule Alternera.Accounts.Changes.CreatePartitionsOnEnable do
  @moduledoc """
  Ash change that creates a tenant's missing partitions before a disabled
  tenant is enabled.

  `PartitionMaintenanceWorker` skips disabled tenants. Hours are created two
  days ahead, other intervals four weeks or more, so a tenant disabled for
  longer has no partition for now. What it records until the next maintenance
  would go to its default partition, which retention never touches, and there
  it blocks creating the partitions of its hours.

  Runs from `before_transaction`: no traffic is let in until the partitions
  are there, and their DDL is not held in the update's transaction. The write
  waits for it, up to some hundred statements for an hourly tenant. A failure
  is logged and the tenant is still enabled. Skipped under the SQL sandbox,
  as `CreateTenantPartitions` is, unless the changeset's context says
  `provision_sync: true`.
  """

  use Ash.Resource.Change

  alias Alternera.Accounts.Hooks

  @impl true
  def change(changeset, _opts, _context) do
    if changeset.data.disabled == true and
         Ash.Changeset.get_attribute(changeset, :disabled) == false and create?(changeset) do
      Ash.Changeset.before_transaction(changeset, fn changeset ->
        Hooks.tenant_enabling(changeset.data.id)
        changeset
      end)
    else
      changeset
    end
  end

  defp create?(changeset) do
    Map.get(changeset.context, :provision_sync, false) == true or not using_sandbox_pool?()
  end

  defp using_sandbox_pool? do
    :alternera |> Application.get_env(Alternera.Repo, []) |> Keyword.get(:pool) ==
      Ecto.Adapters.SQL.Sandbox
  end
end
