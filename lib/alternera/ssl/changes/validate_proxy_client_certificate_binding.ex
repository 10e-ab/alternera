defmodule Alternera.SSL.Changes.ValidateProxyClientCertificateBinding do
  @moduledoc """
  Update-time validation of a `Alternera.SSL.ProxyClientCertificate`'s
  binding to a `Alternera.Accounts.Client`.

  Certificates are registered (or generated) before the client that will
  present them exists, so binding happens on update — typically from the
  create-a-client flow, which registers certificates first and then
  attaches the ones the new user may present.

  Only the binding is checked here; certificate material is immutable, so
  `Alternera.SSL.Changes.ValidateProxyClientCertificate` (create-time)
  owns everything derived from the PEM.

  Rules:

    * `nil` unbinds — allowed, and the parked certificate simply stops
      authenticating (`ProxyClientCertStore` refuses it as `:unassigned`).
    * a given id must resolve to a client in the SAME tenant, else
      `client_not_found` — the same error for "does not exist" and
      "belongs to another tenant", so the API cannot be used to probe other
      tenants' client ids (matching the create-time change).
  """
  use Ash.Resource.Change

  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.SSL.Errors.ClientNotFound

  @impl true
  def change(changeset, _opts, _context) do
    # before_action, i.e. AFTER policy authorization — an unauthorized caller
    # must get 403 rather than a validation error that reveals whether a
    # client id exists.
    Ash.Changeset.before_action(changeset, &validate_binding/1)
  end

  defp validate_binding(changeset) do
    case Ash.Changeset.get_attribute(changeset, :client_id) do
      nil ->
        changeset

      client_id ->
        case Ash.get(Client, client_id, tenant: changeset.tenant, authorize?: false) do
          {:ok, _client} ->
            changeset

          {:error, error} ->
            Logger.warning(
              "[ProxyClientCertificate] refusing to bind certificate to client " <>
                "#{inspect(client_id)} in tenant #{inspect(changeset.tenant)}: #{inspect(error)}"
            )

            Ash.Changeset.add_error(changeset, ClientNotFound.exception([]))
        end
    end
  end
end
