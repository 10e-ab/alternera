defmodule AlterneraProxy.Pipelines.Changes.ValidateSourceExchange do
  @moduledoc """
  Refuses an update that links a pipeline to an exchange its tenant has not
  recorded (the editor's Connected Exchange box, `source_exchange_id`).

  Only a change to another exchange is checked: clearing the link (nil) and
  keeping the current one are not, so a pipeline whose exchange retention
  has since removed still saves. The exchange is read in the pipeline's
  tenant, so an exchange of another tenant is not found. As in
  `SeedFromExchange`, the read runs as the system actor: the update policy
  already requires `tenant_admin` in that tenant, who may read its
  exchanges. The exchange read goes into the changeset context
  (`:linked_exchange`) for `SnapshotLinkedExchange`.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Proxy.HttpExchange

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :source_exchange_id) do
      validate(changeset, Ash.Changeset.get_attribute(changeset, :source_exchange_id))
    else
      changeset
    end
  end

  defp validate(changeset, nil), do: changeset

  defp validate(changeset, exchange_id) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    case Ash.get(HttpExchange, exchange_id,
           actor: AlterneraProxy.SystemActor.new(),
           tenant: tenant_id,
           error?: false
         ) do
      {:ok, %HttpExchange{} = exchange} ->
        # For `SnapshotLinkedExchange`, which copies it.
        Ash.Changeset.set_context(changeset, %{linked_exchange: exchange})

      {:ok, nil} ->
        Logger.warning(
          "Pipeline #{changeset.data.id}: refused to link exchange #{exchange_id}, " <>
            "not recorded in tenant #{inspect(tenant_id)}"
        )

        refuse(changeset)

      {:error, error} ->
        Logger.error(
          "Pipeline #{changeset.data.id}: failed to read exchange #{exchange_id} " <>
            "to link it: #{inspect(error)}"
        )

        refuse(changeset)
    end
  end

  defp refuse(changeset) do
    Ash.Changeset.add_error(changeset,
      field: :source_exchange_id,
      message: "No exchange with this id is recorded for this tenant"
    )
  end
end
