defmodule AlterneraProxyWeb.Plugs.RequireEnabledKeyTenant do
  @moduledoc """
  Refuses an API key bound to a disabled tenant, for every route in the
  `:tenant_api` pipeline (`/api/system`, `/api/test` and the export/import
  API).

  Disable Tenant used to disable the tenant's API keys too, so such a key
  failed authentication everywhere. That cascade is gone, because Enable
  Tenant could not restore the per-key state it destroyed, and the check now
  sits on the request. The key's own binding is what gets asked here, once,
  before any controller runs. The tenant a `/api/system` or `/api/test` route
  names is judged afterwards by `AlterneraProxyWeb.OperationalApiAccess`, for
  access and role but not for being disabled: `PATCH /api/system/tenants/:id`
  is one of the ways to re-enable a tenant. The export/import routes also
  check the tenant in their path through `Plugs.AuthorizeTenant`; this plug
  answers first, with the same status and message.

  A key bound to no tenant passes. What it may do is up to the routes behind
  the pipeline.
  """

  @behaviour Plug

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn, only: [halt: 1, put_status: 2]

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxyWeb.TenantAccess

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case key_tenant_id(conn.assigns[:current_user]) do
      nil ->
        conn

      tenant_id ->
        case TenantAccess.tenant_enabled(tenant_id, "#{conn.method} #{conn.request_path}") do
          :ok -> conn
          {:error, reason} -> refuse(conn, reason)
        end
    end
  end

  defp key_tenant_id(actor) do
    case ApiKey.from_actor(actor) do
      %{tenant_id: tenant_id} when is_binary(tenant_id) -> tenant_id
      _ -> nil
    end
  end

  # TenantAccess has already logged the refusal. The messages match
  # `Plugs.AuthorizeTenant`, so an export or import request reads the same
  # whichever of the two refuses it.
  defp refuse(conn, reason) do
    {status, message} = response_for(reason)

    conn
    |> put_status(status)
    |> json(%{error: message})
    |> halt()
  end

  defp response_for(:tenant_disabled), do: {:forbidden, "This tenant is disabled"}
  defp response_for(:tenant_not_found), do: {:not_found, "Tenant not found"}
  defp response_for(:tenant_unreadable), do: {:forbidden, "Tenant could not be verified"}
end
