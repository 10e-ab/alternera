defmodule AlterneraProxy.Resource.Changes.NotifyHost do
  @moduledoc """
  Tells the host that a record changed, once its transaction has committed,
  so the proxy's lookup cache drops it on every node
  (`c:AlterneraProxy.Resource.Host.changed/3`). Only a resource with `cache`
  on carries it (`AlterneraProxy.Resource.Transformers.AddCacheChange`).

  The key is the record's lookup key value, or its primary key when the
  resource has none. An update that changes the lookup key reports the old
  value as well as the new one, so a lookup by the old key no longer finds
  the record. A failed write reports nothing.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Resource.Host
  alias AlterneraProxy.Resource.Info

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, result} ->
        notify(changeset, result)
        {:ok, result}

      _changeset, error ->
        error
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp notify(changeset, result) do
    resource = changeset.resource
    tenant = result_tenant(changeset, result)
    name = Info.name(resource)

    resource
    |> keys(changeset.data, result)
    |> Enum.each(&Host.impl().changed(tenant, name, &1))
  end

  defp keys(resource, data, result) do
    field = Info.lookup_key(resource) || hd(Ash.Resource.Info.primary_key(resource))

    [value(data, field), value(result, field)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp value(%{} = record, field) do
    case Map.get(record, field) do
      %Ash.NotLoaded{} -> nil
      value -> value
    end
  end

  defp result_tenant(changeset, result) do
    changeset.tenant || Map.get(result, Info.tenant_attribute())
  end
end
