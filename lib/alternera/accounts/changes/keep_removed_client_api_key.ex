defmodule Alternera.Accounts.Changes.KeepRemovedClientApiKey do
  @moduledoc """
  Keeps the hash of a client API key being destroyed in
  `Accounts.RemovedClientApiKey`, in the same transaction, so that a
  request still sending the key is matched to it on the client's page.
  A failed write fails the destroy: a key removed without its hash would
  leave its leftover traffic unexplained.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Accounts.RemovedClientApiKey
  alias Alternera.SystemActor

  # Only an after_action hook, no attribute change: safe on an atomic destroy.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, key ->
      case keep(key) do
        {:ok, _kept} ->
          {:ok, key}

        {:error, error} ->
          Logger.error(
            "[KeepRemovedClientApiKey] could not keep key #{key.id}: #{inspect(error)}"
          )

          {:error, error}
      end
    end)
  end

  @doc "Keeps the hash of `key`, which is about to go or has gone."
  @spec keep(struct()) :: {:ok, struct()} | {:error, term()}
  def keep(key) do
    RemovedClientApiKey
    |> Ash.Changeset.for_create(
      :keep,
      %{
        id: key.id,
        key_hash: key.key_hash,
        digest_encrypted: key.digest_encrypted,
        key_hint: key.key_hint,
        client_id: key.client_id,
        existing_pair: is_binary(key.existing_client_id),
        removed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      },
      actor: SystemActor.new(),
      tenant: key.tenant_id
    )
    |> Ash.create()
  end
end
