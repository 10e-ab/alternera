defmodule AlterneraProxy.SSL.Changes.ValidateProxyClientCertificateBinding do
  @moduledoc """
  Update-time validation of a `AlterneraProxy.SSL.ProxyClientCertificate`'s
  binding to a `AlterneraProxy.Accounts.ProxyUser`.

  Certificates are registered (or generated) before the proxy user that will
  present them exists, so binding happens on update — typically from the
  create-a-proxy-user flow, which registers certificates first and then
  attaches the ones the new user may present.

  Only the binding is checked here; certificate material is immutable, so
  `AlterneraProxy.SSL.Changes.ValidateProxyClientCertificate` (create-time)
  owns everything derived from the PEM.

  Rules:

    * `nil` unbinds — allowed, and the parked certificate simply stops
      authenticating (`ProxyClientCertStore` refuses it as `:unassigned`).
    * a given id must resolve to a proxy user in the SAME tenant, else
      `proxy_user_not_found` — the same error for "does not exist" and
      "belongs to another tenant", so the API cannot be used to probe other
      tenants' proxy-user ids (matching the create-time change).
  """
  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.SSL.Errors.ProxyUserNotFound

  @impl true
  def change(changeset, _opts, _context) do
    # before_action, i.e. AFTER policy authorization — an unauthorized caller
    # must get 403 rather than a validation error that reveals whether a
    # proxy-user id exists.
    Ash.Changeset.before_action(changeset, &validate_binding/1)
  end

  defp validate_binding(changeset) do
    case Ash.Changeset.get_attribute(changeset, :proxy_user_id) do
      nil ->
        changeset

      proxy_user_id ->
        case Ash.get(ProxyUser, proxy_user_id, tenant: changeset.tenant, authorize?: false) do
          {:ok, _proxy_user} ->
            changeset

          {:error, error} ->
            Logger.warning(
              "[ProxyClientCertificate] refusing to bind certificate to proxy user " <>
                "#{inspect(proxy_user_id)} in tenant #{inspect(changeset.tenant)}: #{inspect(error)}"
            )

            Ash.Changeset.add_error(changeset, ProxyUserNotFound.exception([]))
        end
    end
  end
end
