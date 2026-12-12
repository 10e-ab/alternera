defmodule Alternera.Accounts.Validations.ClientInTenant do
  @moduledoc """
  Refuses a row whose `client_id` names a client of another tenant.

  The foreign key references `clients.id` alone and the create policy
  checks membership in the row's own tenant, so without this a tenant admin
  who knew another tenant's client id could attach a source address to
  that user. The lookup bypasses authorization on purpose: the check is about
  data integrity, not about what the actor may read.

  An unknown user is refused with the same error as a foreign one, so the
  response does not tell the two apart.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Accounts.Client

  @mismatch "must belong to the same tenant"

  @impl true
  def validate(changeset, _opts, _context) do
    client_id = Ash.Changeset.get_attribute(changeset, :client_id)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    # A missing id is the attribute's own `allow_nil?` error to report.
    if is_nil(client_id),
      do: :ok,
      else: check_tenant(client_id, tenant_id)
  end

  defp check_tenant(client_id, tenant_id) do
    case Ash.get(Client, client_id, authorize?: false) do
      {:ok, %Client{tenant_id: ^tenant_id}} ->
        :ok

      {:ok, %Client{}} ->
        {:error, field: :client_id, message: @mismatch}

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} ->
        {:error, field: :client_id, message: @mismatch}

      {:error, error} ->
        Logger.error(
          "[ClientInTenant] could not read client #{inspect(client_id)}: " <>
            inspect(error)
        )

        {:error, field: :client_id, message: "could not be verified"}
    end
  end
end
