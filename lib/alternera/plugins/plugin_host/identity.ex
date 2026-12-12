defmodule Alternera.Plugins.PluginHost.Identity do
  @moduledoc """
  The proxy's answer to `Plugin.Provisional.Identity` (Pass client identity): the
  claims of an assertion naming the exchange's signed-in client
  (`Proxy.ClientIdentityToken.claims/4`, from the request's `auth_info`, the
  client or the token's subject), signed with the tenant's key
  (`Proxy.ClientIdentityToken.sign/2`).
  """

  alias Alternera.Proxy.ClientIdentityToken

  require Logger

  @doc "See `Plugin.Provisional.Identity.caller/3`."
  def client_claims(context, audience, lifetime_seconds) do
    request = Map.get(context, :exchange_request) || %{}
    tenant_id = Map.get(context, :tenant_id)

    case ClientIdentityToken.claims(
           Map.get(request, :auth_info),
           tenant_id,
           audience,
           lifetime_seconds
         ) do
      nil -> :anonymous
      claims -> {:ok, claims}
    end
  end

  @doc "See `Plugin.Provisional.Identity.sign/2`."
  def sign_client_identity(context, claims) do
    tenant_id = Map.get(context, :tenant_id)

    case ClientIdentityToken.sign(tenant_id, claims) do
      {:ok, token} ->
        {:ok, token}

      {:error, detail} ->
        Logger.warning(
          "[Pass client identity] could not sign for tenant #{tenant_id}: #{inspect(detail)}"
        )

        {:error, to_string(detail)}
    end
  end
end
