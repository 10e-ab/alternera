defmodule Alternera.Checks.HandlesClientKeys.Create do
  @moduledoc """
  `Alternera.Checks.HandlesClientKeys` for making a key: the record does
  not exist yet, so the client and the tenant are the changeset's, and the same SQL
  condition is asked of the database.
  """

  use Ash.Policy.SimpleCheck

  require Logger

  alias Alternera.Checks.HandlesClientKeys

  @impl true
  def describe(_opts), do: "actor handles the keys of the client the key is made for"

  @impl true
  def match?(%{id: user_id}, %{changeset: %Ash.Changeset{} = changeset}, _opts)
      when is_binary(user_id) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant

    case Ash.Changeset.get_attribute(changeset, :client_id) do
      client_id when is_binary(client_id) and is_binary(tenant_id) ->
        handles?(client_id, tenant_id, user_id)

      _ ->
        false
    end
  end

  def match?(_actor, _context, _opts), do: false

  defp handles?(client_id, tenant_id, user_id) do
    with {:ok, client} <- Ecto.UUID.dump(client_id),
         {:ok, tenant} <- Ecto.UUID.dump(tenant_id),
         {:ok, user} <- Ecto.UUID.dump(user_id),
         {:ok, %{rows: [[true]]}} <-
           Alternera.Repo.query("SELECT " <> HandlesClientKeys.sql(), [client, tenant, user]) do
      true
    else
      {:ok, _} ->
        false

      :error ->
        false

      {:error, error} ->
        Logger.error(
          "HandlesClientKeys: the check of #{user_id} on #{client_id} failed: #{inspect(error)}"
        )

        false
    end
  end
end
