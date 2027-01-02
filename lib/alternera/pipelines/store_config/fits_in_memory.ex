defmodule Alternera.Pipelines.StoreConfig.FitsInMemory do
  @moduledoc """
  Refuses a persistent store that is too large for a copy on every instance
  (`Pipelines.Store.Copies`) the settings that need one: `reads` from memory,
  and any `during_outage` but refuse. Asked only when a store that is
  persistent already is given one of them: a new one starts empty, and one that
  has grown too large since can have its other settings changed.

  A store whose size cannot be read is let through, after logging: its copy
  is measured again before it is used.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Pipelines.Store.Copies

  @impl true
  def validate(changeset, _opts, _context) do
    stored = stored(changeset)

    with %{kind: :persistent} <- stored,
         :persistent <- Ash.Changeset.get_attribute(changeset, :kind),
         [field | _] <- Enum.filter([:reads, :during_outage], &needs_copy?(changeset, stored, &1)),
         {:error, why} <- Copies.fits?(stored.tenant_id, stored.name) do
      {:error, field: field, message: "needs the whole store in memory: #{why}"}
    else
      _fits_or_not_asked -> :ok
    end
  end

  defp needs_copy?(changeset, stored, field) do
    value = Ash.Changeset.get_attribute(changeset, field)

    value != Map.fetch!(stored, field) and
      {field, value} not in [
        {:reads, :database},
        {:during_outage, :refuse}
      ] and not (field == :during_outage and stored.during_outage != :refuse)
  end

  defp stored(%{action_type: :update, data: data}), do: data

  # The row an upsert replaces. A plain create of a name that exists fails on
  # the identity.
  defp stored(changeset) do
    tenant_id =
      Ash.Changeset.get_argument_or_attribute(changeset, :tenant_id) || changeset.tenant

    name = Ash.Changeset.get_attribute(changeset, :name)

    if is_binary(tenant_id) and is_binary(name) do
      # Through the changeset's resource, which names this module.
      case changeset.resource
           |> Ash.Query.for_read(:by_name, %{tenant_id: tenant_id, name: name})
           |> Ash.read_one(authorize?: false, tenant: tenant_id) do
        {:ok, row} ->
          row

        {:error, error} ->
          Logger.error(
            "Pipeline store: could not read the settings of #{name} (tenant #{tenant_id}) " <>
              "before a change: #{inspect(error)}"
          )

          nil
      end
    end
  end
end
