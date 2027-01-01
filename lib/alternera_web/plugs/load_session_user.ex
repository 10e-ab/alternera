defmodule AlterneraWeb.Plugs.LoadSessionUser do
  @moduledoc """
  Assigns the session's user as `current_user`, in place of
  AshAuthentication's `:load_from_session`, which signs a user out when the
  database cannot be read (`AlterneraWeb.SessionUser`).
  """

  @behaviour Plug

  alias AlterneraWeb.SessionUser

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts), do: SessionUser.load(conn)
end
