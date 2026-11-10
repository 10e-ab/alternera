defmodule AlterneraProxy.Plugins.PluginHost.Identity do
  @moduledoc """
  The proxy's answer to `Plugin.Provisional.Identity` (Assert caller): the
  claims of an assertion naming the exchange's signed-in caller
  (`Proxy.CallerAssertion.claims/4`, from the request's `auth_info`, the
  proxy user or the token's subject), signed with the tenant's key
  (`Proxy.CallerAssertion.sign/2`).
  """

  alias AlterneraProxy.Proxy.CallerAssertion

  require Logger

  @doc "See `Plugin.Provisional.Identity.caller/3`."
  def caller_claims(context, audience, lifetime_seconds) do
    request = Map.get(context, :exchange_request) || %{}
    tenant_id = Map.get(context, :tenant_id)

    case CallerAssertion.claims(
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
  def sign_caller(context, claims) do
    tenant_id = Map.get(context, :tenant_id)

    case CallerAssertion.sign(tenant_id, claims) do
      {:ok, token} ->
        {:ok, token}

      {:error, detail} ->
        Logger.warning(
          "[Assert caller] could not sign for tenant #{tenant_id}: #{inspect(detail)}"
        )

        {:error, to_string(detail)}
    end
  end
end
