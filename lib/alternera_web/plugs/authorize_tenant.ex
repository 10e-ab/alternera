defmodule AlterneraWeb.Plugs.AuthorizeTenant do
  @moduledoc """
  Refuses an export, import or certificate-download request whose caller may
  not act in the tenant the path (or `?tenant_id=`) names.

  All three controllers mount this, and it answers through
  `AlterneraWeb.TenantAccess` — the same rules the JSON:API router and the
  webhook apply, including the one a hand-written membership check keeps
  missing: a **tenant-bound API key is confined to its own tenant**, whatever
  memberships its user holds elsewhere. A membership check alone let a key for
  one tenant export another the user happened to belong to.

  It then refuses a **disabled** tenant. That used to be covered indirectly,
  by the tenant page disabling every API key and client when a tenant was
  disabled; that cascade is gone, so the check belongs on the request, where
  the MCP and JSON:API surfaces already make it.

  Options:

    * `:browser_redirect` — the path a denied *browser* request is sent to with
      a flash. API requests, and a request with no actor at all, always get
      JSON.

    * `:export` — `true` where the request exports: it then also needs a
      role that may (`Alternera.ExportImport.Picks.may_export?/2`), which a
      log viewer's is not.

  "Browser request" means the request negotiated HTML, which is what the
  pipelines already encode: `:browser_authenticated` accepts only `html`,
  `:tenant_api` only `json`. That is a wider net than the `_browser` action
  suffix this started with — `CertificateController`'s downloads are browser
  routes without the suffix — and it lands the same way for the export and
  import actions the suffix was written for.
  """

  @behaviour Plug

  import Phoenix.Controller, only: [get_format: 1, json: 2, put_flash: 3, redirect: 2]
  import Plug.Conn, only: [halt: 1, put_status: 2]

  require Logger

  alias Alternera.ExportImport.Picks
  alias AlterneraWeb.TenantAccess

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    with {:ok, actor} <- fetch_actor(conn),
         {:ok, tenant_id} <- fetch_tenant_id(conn, actor),
         :ok <- TenantAccess.allows?(actor, tenant_id),
         :ok <- TenantAccess.tenant_enabled(tenant_id, request(conn)),
         :ok <- may_export(conn, actor, tenant_id, opts) do
      conn
    else
      {:error, reason} -> deny(conn, reason, opts)
    end
  end

  # Both pipelines put the signed-in user (or the API key's owner) in
  # `current_user`; there is no system-actor fallback for a request without
  # one.
  defp fetch_actor(conn) do
    case conn.assigns[:current_user] do
      nil ->
        Logger.warning("Refused #{request(conn)}: no authenticated user")
        {:error, :unauthenticated}

      actor ->
        {:ok, actor}
    end
  end

  defp fetch_tenant_id(conn, actor) do
    case conn.params["tenant_id"] || Map.get(actor, :current_tenant_id) do
      tenant_id when is_binary(tenant_id) ->
        {:ok, tenant_id}

      _ ->
        Logger.warning("Refused #{request(conn)}: no tenant in the path and none current")
        {:error, :no_tenant}
    end
  end

  defp may_export(conn, actor, tenant_id, opts) do
    if Keyword.get(opts, :export, false) and not Picks.may_export?(actor, tenant_id) do
      Logger.warning(
        "Refused #{request(conn)}: #{inspect(Map.get(actor, :id))} may not export from " <>
          "tenant #{tenant_id}"
      )

      {:error, :may_not_export}
    else
      :ok
    end
  end

  defp request(conn), do: "#{conn.method} #{conn.request_path}"

  defp deny(conn, reason, opts) do
    {status, message} = response_for(reason)
    redirect_to = Keyword.get(opts, :browser_redirect)

    conn
    |> refuse(status, message, redirect_to)
    |> halt()
  end

  defp refuse(conn, status, message, redirect_to) do
    if is_binary(redirect_to) and browser_action?(conn) do
      conn |> put_flash(:error, message) |> redirect(to: redirect_to)
    else
      conn |> put_status(status) |> json(%{error: message})
    end
  end

  defp response_for(:unauthenticated), do: {:unauthorized, "Unauthorized"}
  defp response_for(:no_tenant), do: {:forbidden, "No tenant selected"}
  defp response_for(:tenant_disabled), do: {:forbidden, "This tenant is disabled"}
  defp response_for(:tenant_not_found), do: {:not_found, "Tenant not found"}
  defp response_for(:tenant_unreadable), do: {:forbidden, "Tenant could not be verified"}
  defp response_for(:may_not_export), do: {:forbidden, Picks.export_refusal()}
  defp response_for(_forbidden), do: {:forbidden, "You do not have access to this tenant"}

  # A request with no actor is JSON either way: the browser routes sit behind
  # an authenticated live_session, so reaching here without one is a
  # misconfiguration, not a user mistake worth a flash.
  defp browser_action?(conn) do
    conn.assigns[:current_user] != nil and get_format(conn) == "html"
  end
end
