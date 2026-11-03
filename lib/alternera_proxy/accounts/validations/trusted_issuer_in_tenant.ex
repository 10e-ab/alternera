defmodule AlterneraProxy.Accounts.Validations.TrustedIssuerInTenant do
  @moduledoc """
  Refuses a row whose `trusted_issuer_id` names another tenant's issuer, as
  `ProxyUserInTenant` does for proxy users: the foreign key alone would let
  a tenant admin who knew the id map subjects of an issuer it does not own.
  An unknown issuer is refused with the same error as a foreign one.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Accounts.TrustedIssuer

  @mismatch "must belong to the same tenant"

  @impl true
  def validate(changeset, _opts, _context) do
    issuer_id = Ash.Changeset.get_attribute(changeset, :trusted_issuer_id)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    if is_nil(issuer_id), do: :ok, else: check_tenant(issuer_id, tenant_id)
  end

  defp check_tenant(issuer_id, tenant_id) do
    case Ash.get(TrustedIssuer, issuer_id, authorize?: false, not_found_error?: false) do
      {:ok, %TrustedIssuer{tenant_id: ^tenant_id}} ->
        :ok

      {:ok, _other_or_nil} ->
        {:error, field: :trusted_issuer_id, message: @mismatch}

      {:error, error} ->
        Logger.error(
          "[TrustedIssuerInTenant] could not read trusted issuer #{inspect(issuer_id)}: " <>
            inspect(error)
        )

        {:error, field: :trusted_issuer_id, message: "could not be verified"}
    end
  end
end
