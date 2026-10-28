defmodule AlterneraProxyWeb.Plugs.RequireOperator do
  @moduledoc """
  Plug that ensures the user is authenticated and is the installation
  operator (`is_super_admin`), WITHOUT the PRO licensing check.

  `RequireSuperAdmin` gates the product's admin panel, which is a PRO
  feature. Operator infrastructure tooling (LiveDashboard, Oban dashboard)
  must remain reachable on every tier, so this plug checks only the
  operator flag on the user record.

  Redirects to sign-in if not authenticated.
  Returns 403 Forbidden if authenticated but not the operator.
  """
  use AlterneraProxyWeb, :verified_routes
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2, put_flash: 3]

  def init(opts), do: opts

  def call(conn, _opts) do
    case conn.assigns[:current_user] do
      %{is_super_admin: true} ->
        conn

      nil ->
        conn
        |> put_flash(:error, "You must be logged in to access this page")
        |> redirect(to: ~p"/sign-in")
        |> halt()

      _user ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, "Forbidden: operator access required")
        |> halt()
    end
  end
end
