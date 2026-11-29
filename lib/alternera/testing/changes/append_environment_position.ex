defmodule Alternera.Testing.Changes.AppendEnvironmentPosition do
  @moduledoc """
  Puts a new `Alternera.Testing.Environment` last in its tenant's
  order: one past the highest `position` the tenant holds, 1 for its first.

  Two environments created at the same moment can get the same position;
  lists break the tie by name, and the next `reorder` numbers them apart.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Testing.Environment

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id) || context.tenant

      case last_position(tenant_id) do
        {:ok, last} ->
          Ash.Changeset.force_change_attribute(changeset, :position, last + 1)

        {:error, error} ->
          Logger.error(
            "Failed to read the environments of tenant #{tenant_id} for a new one's position: " <>
              inspect(error)
          )

          Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  defp last_position(nil), do: {:ok, 0}

  defp last_position(tenant_id) do
    Environment
    |> Ash.Query.sort(position: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:position])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, [%{position: position}]} -> {:ok, position}
      {:ok, []} -> {:ok, 0}
      {:error, error} -> {:error, error}
    end
  end
end
