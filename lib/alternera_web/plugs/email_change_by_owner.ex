defmodule AlterneraWeb.Plugs.EmailChangeByOwner do
  @moduledoc """
  An email change is applied only from a browser signed in as the account
  whose address changes (F57).

  The confirmation link goes to the NEW address, which nothing has shown
  belongs to the account's owner, and the confirm action needs only the
  token in it. Whoever received a mistyped address could apply the change,
  and with the login email theirs, reset the password. So the confirm POST
  (`POST /auth/user/confirm_change`) runs only when the session's user is
  the token's subject; any other browser is sent to sign in, and comes back
  to the confirmation page afterwards (`:return_to`). Every other request
  passes untouched. Runs after `Plugs.LoadSessionUser` in the `:browser`
  pipeline.
  """

  import Plug.Conn
  import Phoenix.Controller, only: [put_flash: 3, redirect: 2]
  require Logger

  @confirm_path ["auth", "user", "confirm_change"]

  def init(opts), do: opts

  def call(%Plug.Conn{method: "POST", path_info: @confirm_path} = conn, _opts) do
    # The confirm page's form posts the token nested under the resource
    # (`user[confirm]`); the strategy takes either shape, so must this.
    token = conn.params["confirm"] || get_in(conn.params, ["user", "confirm"])

    if owner?(conn, token) do
      conn
    else
      Logger.info(
        "[EmailChangeByOwner] email-change confirmation refused: not the owner's session"
      )

      conn
      |> put_session(:return_to, return_to(token))
      |> put_flash(:info, "Sign in as the account's owner to confirm the new email address.")
      |> redirect(to: "/sign-in")
      |> halt()
    end
  end

  def call(conn, _opts), do: conn

  defp owner?(conn, token) when is_binary(token) do
    with %{} = user <- conn.assigns[:current_user],
         {:ok, %{"sub" => subject}} <- AshAuthentication.Jwt.peek(token) do
      subject == AshAuthentication.user_to_subject(user)
    else
      _ -> false
    end
  end

  defp owner?(_conn, _token), do: false

  defp return_to(token) when is_binary(token),
    do: "/confirm_change/" <> URI.encode_www_form(token)

  defp return_to(_token), do: "/settings"
end
