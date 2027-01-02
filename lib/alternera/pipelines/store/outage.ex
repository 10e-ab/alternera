defmodule Alternera.Pipelines.Store.Outage do
  @moduledoc """
  What an outage of the database does to the persistent stores: those that
  stop, and those that can only be read. Shown before an administrator declares
  the database offline (Admin → Offline mode) and while it is away (Database
  outage).

  From what this node has in memory (`Store.Copies`, and the pipelines it
  serves), since there may be no database to ask. A store that takes reads and
  writes is not among them.
  """

  alias Alternera.DatabaseOfflineMode
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Store.Copies
  alias Alternera.Pipelines.StoreRefs

  @type affected :: %{
          tenant_id: String.t(),
          store: String.t(),
          effect: :stops | :read_only,
          why: String.t() | nil,
          copied_at: DateTime.t() | nil,
          pipelines: [String.t()]
        }

  @doc """
  The stores of `tenants` (ids, or `:all`) that stop or are only read, by
  tenant, those that stop first. `pipelines` are those with the store's name
  written in a step.
  """
  @spec affected(:all | [String.t()]) :: [affected()]
  def affected(tenants \\ :all) do
    stores =
      for {{tenant_id, name}, copy} <- Copies.all(),
          tenants == :all or tenant_id in tenants,
          {effect, why} <- [effect(copy)],
          effect != :none,
          do: %{
            tenant_id: tenant_id,
            store: name,
            effect: effect,
            why: why,
            copied_at: if(effect == :read_only, do: copy.synced_at)
          }

    stores
    |> Enum.group_by(& &1.tenant_id)
    |> Enum.flat_map(fn {tenant_id, stores} ->
      used = used(tenant_id)
      for store <- stores, do: Map.put(store, :pipelines, Map.get(used, store.store, []))
    end)
    |> Enum.sort_by(&{&1.tenant_id, &1.effect != :stops, &1.store})
  end

  @doc "How many writes this node has made without the database and has still to store."
  @spec kept() :: non_neg_integer()
  defdelegate kept, to: Copies, as: :kept_count

  defp effect(copy), do: if(DatabaseOfflineMode.enabled?(), do: with_mode(copy), else: mode_off())

  # Without the mode no instance knows that the database is away.
  defp mode_off, do: {:stops, "Database offline mode is off"}

  defp with_mode(%{settings: %{during_outage: :refuse}}), do: {:stops, nil}
  defp with_mode(%{state: :too_large}), do: {:stops, "Too large to hold in memory"}
  defp with_mode(%{state: :ready, settings: %{during_outage: :read_only}}), do: {:read_only, nil}
  defp with_mode(%{state: :ready}), do: {:none, nil}
  defp with_mode(_not_loaded), do: {:stops, "Not in memory yet"}

  defp used(tenant_id) do
    for pipeline <- Engine.tenant_pipelines(tenant_id),
        {reads, writes} = StoreRefs.refs(pipeline),
        name <- MapSet.union(reads, writes) do
      {name, pipeline.name}
    end
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end
end
