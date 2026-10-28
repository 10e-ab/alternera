defmodule AlterneraProxyWeb.Plugs.RequireAuthenticatedUser do
  @moduledoc """
  Plug that ensures the user is authenticated before proceeding.

  Returns 401 Unauthorized if no user is present in the connection assigns.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2, put_flash: 3]

  def init(opts), do: opts

  def call(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
    else
      conn
      |> put_flash(:error, "You must be logged in to access this page")
      |> redirect(to: "/sign-in")
      |> halt()
    end
  end
end
