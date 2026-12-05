defmodule Alternera.Testing.Actions.ReorderEnvironments do
  @moduledoc """
  `Alternera.Testing.Environment`'s `reorder`: numbers the tenant's
  environments 1, 2, … in the order `ids` gives. `ids` must name every
  environment of the tenant exactly once, so an order is never half
  applied. The built-in Saved environment is always first: wherever `ids`
  lists it, it is put at the front (a client that puts the environments it
  names first, as the CLI's `envs reorder` does, need not know of it). Only
  the positions that change are written, in one transaction (the action's).
  """

  use Ash.Resource.Actions.Implementation

  require Logger

  alias Ash.Error.Changes.InvalidArgument

  @impl true
  # The resource comes from `input`, not an alias: `Environment` names this
  # module in its `run`, a compile-time reference, and a reference back
  # would make a compile cycle.
  def run(input, _opts, _context) do
    tenant_id = input.tenant
    ids = input.arguments.ids

    with {:ok, environments} <- read_all(input.resource, tenant_id),
         :ok <- same_set(ids, environments) do
      ids = saved_first(ids, environments)
      by_id = Map.new(environments, &{&1.id, &1})

      ids
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, ids}, fn {id, position}, ok ->
        case write_position(Map.fetch!(by_id, id), position, tenant_id) do
          :ok -> {:cont, ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  defp read_all(_resource, nil), do: {:error, "a tenant is required to reorder environments"}

  defp read_all(resource, tenant_id) do
    case Ash.read(resource, tenant: tenant_id, authorize?: false) do
      {:ok, environments} ->
        {:ok, environments}

      {:error, error} ->
        Logger.error("Failed to read the environments of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp same_set(ids, environments) do
    stored = environments |> Enum.map(& &1.id) |> Enum.sort()

    if Enum.sort(ids) == stored and length(Enum.uniq(ids)) == length(ids) do
      :ok
    else
      {:error,
       InvalidArgument.exception(
         field: :ids,
         message: "must list every environment of the tenant exactly once"
       )}
    end
  end

  defp saved_first(ids, environments) do
    case Enum.find(environments, & &1.builtin) do
      nil -> ids
      %{id: id} -> [id | List.delete(ids, id)]
    end
  end

  defp write_position(%{position: position}, position, _tenant_id), do: :ok

  defp write_position(environment, position, tenant_id) do
    environment
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:position, position)
    |> Ash.update(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to set the position of environment #{environment.id} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end
end
