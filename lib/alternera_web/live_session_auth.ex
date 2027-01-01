defmodule AlterneraWeb.LiveSessionAuth do
  @moduledoc """
  `AshAuthentication.Phoenix.LiveSession` for the router's authenticated
  `live_session`, minus the second token check on the dead render.

  AshAuthentication's `on_mount` verifies the session token against the token
  table (two queries) on every mount. On the connected mount that is the only
  check there is. On the dead render it repeats what the `:browser`
  pipeline's `Plugs.LoadSessionUser` did a moment earlier in the same
  request: that plug verified the same token, assigned `current_user` (or nil,
  dropping the session key, when the token is gone) and the user it found is
  in the conn's assigns. So the dead render takes `current_user` from there
  via `assign_new/3`, and the connected mount still runs the full check.

  This relies on every route in the `live_session` being behind
  `Plugs.LoadSessionUser`. A route that is not finds no `current_user` in the
  conn, gets nil and is sent to sign-in by
  `AlterneraWeb.LiveUserAuth`: missing the plug fails closed.

  A connected mount that finds no user because the database could not be read
  raises `AlterneraWeb.AccessUnreadableError` (`AlterneraWeb.SessionUser`):
  the client joins again, where a redirect to sign-in would take the
  signed-in user off the page. With the Database offline mode on the copy in
  memory knows the user, and the mount goes on (`AlterneraWeb.OfflineSignIn`).
  """

  import Phoenix.Component, only: [assign: 3, assign_new: 3]

  alias AlterneraWeb.OfflineSignIn
  alias AlterneraWeb.SessionUser
  alias AshAuthentication.Phoenix.LiveSession

  @doc """
  `AshAuthentication.Phoenix.LiveSession.opts/1` with this module in place of
  its `on_mount` hook. Pass the result to `live_session/3`.
  """
  @spec opts(keyword()) :: keyword()
  def opts(custom_opts \\ []) do
    custom_opts
    |> LiveSession.opts()
    |> Keyword.update!(:on_mount, fn hooks ->
      Enum.map(hooks, fn
        LiveSession -> __MODULE__
        hook -> hook
      end)
    end)
  end

  def on_mount(:default, params, session, socket) do
    cond do
      not Phoenix.LiveView.connected?(socket) ->
        {:cont, socket |> assign_tenant(session) |> assign_new(:current_user, fn -> nil end)}

      OfflineSignIn.active?() ->
        user = OfflineSignIn.user(session["user_token"])
        {:cont, socket |> assign_tenant(session) |> assign(:current_user, user)}

      true ->
        {:cont, socket} = LiveSession.on_mount(:default, params, session, socket)

        if is_nil(socket.assigns[:current_user]),
          do: {:cont, assign(socket, :current_user, SessionUser.recover(session))},
          else: {:cont, socket}
    end
  end

  # What `LiveSession.on_mount(:default, ...)` does with the session's tenant,
  # kept so the dead render's assigns match the connected mount's.
  defp assign_tenant(socket, session) do
    case socket.assigns[:current_tenant] || session["tenant"] do
      nil -> socket
      tenant -> assign_new(socket, :current_tenant, fn -> tenant end)
    end
  end
end
