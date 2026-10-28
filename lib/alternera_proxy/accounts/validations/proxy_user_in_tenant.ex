defmodule AlterneraProxy.Accounts.Validations.ProxyUserInTenant do
  @moduledoc """
  Refuses a row whose `proxy_user_id` names a proxy user of another tenant.

  The foreign key references `proxy_users.id` alone and the create policy
  checks membership in the row's own tenant, so without this a tenant admin
  who knew another tenant's proxy-user id could attach a source address to
  that user. The lookup bypasses authorization on purpose: the check is about
  data integrity, not about what the actor may read.

  An unknown user is refused with the same error as a foreign one, so the
  response does not tell the two apart.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Accounts.ProxyUser

  @mismatch "must belong to the same tenant"

  @impl true
  def validate(changeset, _opts, _context) do
    proxy_user_id = Ash.Changeset.get_attribute(changeset, :proxy_user_id)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    # A missing id is the attribute's own `allow_nil?` error to report.
    if is_nil(proxy_user_id),
      do: :ok,
      else: check_tenant(proxy_user_id, tenant_id)
  end

  defp check_tenant(proxy_user_id, tenant_id) do
    case Ash.get(ProxyUser, proxy_user_id, authorize?: false) do
      {:ok, %ProxyUser{tenant_id: ^tenant_id}} ->
        :ok

      {:ok, %ProxyUser{}} ->
        {:error, field: :proxy_user_id, message: @mismatch}

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} ->
        {:error, field: :proxy_user_id, message: @mismatch}

      {:error, error} ->
        Logger.error(
          "[ProxyUserInTenant] could not read proxy user #{inspect(proxy_user_id)}: " <>
            inspect(error)
        )

        {:error, field: :proxy_user_id, message: "could not be verified"}
    end
  end
end
