defmodule AlterneraProxy.Accounts.Validations.IssuerKind do
  @moduledoc """
  A trusted issuer carries what its `kind` checks tokens with: a `jwt` one
  its `jwks_url`, an `introspection` one its `introspection_url` and the
  auth profile the proxy authenticates there with, which must be one of the
  issuer's tenant (`Accounts.Hooks.auth_profile_in_tenant?/2`, since auth
  profiles live above `Accounts`).
  """
  use Ash.Resource.Validation

  alias AlterneraProxy.Accounts.Hooks

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :kind) do
      :introspection -> introspection(changeset)
      _jwt -> required(changeset, :jwks_url, "is required for a JWT issuer")
    end
  end

  defp introspection(changeset) do
    with :ok <- required(changeset, :introspection_url, "is required for introspection"),
         :ok <-
           required(
             changeset,
             :introspection_auth_profile_id,
             "is required for introspection: the auth profile the proxy authenticates with"
           ) do
      profile_in_tenant(changeset)
    end
  end

  defp required(changeset, field, message) do
    case Ash.Changeset.get_attribute(changeset, field) do
      value when is_binary(value) and value != "" -> :ok
      _ -> {:error, field: field, message: message}
    end
  end

  defp profile_in_tenant(changeset) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    profile_id = Ash.Changeset.get_attribute(changeset, :introspection_auth_profile_id)

    if Hooks.auth_profile_in_tenant?(tenant_id, profile_id),
      do: :ok,
      else:
        {:error,
         field: :introspection_auth_profile_id, message: "is no auth profile of this tenant"}
  end
end
