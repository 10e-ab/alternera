defmodule Alternera.Accounts.Changes.KeepDeletedClientPairs do
  @moduledoc """
  Before a client is deleted, keeps the hashes of the client IDs and secrets
  it had from another platform (`Accounts.RemovedClientApiKey`), in the same
  transaction. The client's keys go with it in the database, and at a site
  whose upstream still checks such pairs one without a hash here would be
  passed on as a client only the upstream knows: deleting the client would
  let it in again.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Changes.KeepRemovedClientApiKey
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.ClientApiKey
  alias Alternera.SystemActor

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      client = changeset.data

      with {:ok, _locked} <- lock(client),
           {:ok, pairs} <- pairs(client),
           :ok <- keep(pairs) do
        changeset
      else
        {:error, error} ->
          Logger.error(
            "[KeepDeletedClientPairs] could not keep client #{client.id}'s pairs: #{inspect(error)}"
          )

          Ash.Changeset.add_error(changeset, "Could not keep its client secrets refused")
      end
    end)
  end

  # Until the client is gone no pair can be added to it: the insert's foreign
  # key waits for this lock, and then fails.
  defp lock(client) do
    Client
    |> Ash.Query.filter(id == ^client.id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read(actor: SystemActor.new(), tenant: client.tenant_id)
  end

  defp pairs(client) do
    ClientApiKey
    |> Ash.Query.filter(client_id == ^client.id and not is_nil(existing_client_id))
    |> Ash.read(actor: SystemActor.new(), tenant: client.tenant_id)
  end

  defp keep(pairs) do
    Enum.reduce_while(pairs, :ok, fn pair, :ok ->
      case KeepRemovedClientApiKey.keep(pair) do
        {:ok, _kept} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end
end
