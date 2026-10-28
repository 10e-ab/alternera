defmodule AlterneraProxyWeb.Plugs.RequireSuperAdmin do
  @moduledoc """
  Plug that ensures the user is authenticated and is a super admin.

  Redirects to sign-in if not authenticated.
  Returns 403 Forbidden if authenticated but not a super admin.
  """
  use AlterneraProxyWeb, :verified_routes
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2, put_flash: 3]

  def init(opts), do: opts

  def call(conn, _opts) do
    case conn.assigns[:current_user] do
      %{is_super_admin: true} ->
        if AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass) do
          conn
        else
          conn
          |> put_flash(:error, "Admin panel requires a PRO license")
          |> redirect(to: ~p"/")
          |> halt()
        end

      nil ->
        conn
        |> put_flash(:error, "You must be logged in to access this page")
        |> redirect(to: ~p"/sign-in")
        |> halt()

      _user ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, "Forbidden: super admin access required")
        |> halt()
    end
  end
end
