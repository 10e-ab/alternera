defmodule AlterneraWeb.Plugs.ApiSessionAuth do
  @moduledoc """
  Lets the JSON:API at `/api/json` be called with the signed-in browser
  session, so the Swagger UI at `/api/json/swaggerui` acts as the user who is
  looking at it, without pasting an API key. Only the `/api/json` scope runs
  it (the `:api_session` pipeline); `/api` and the webhooks take keys alone.

  It runs only when the request carries no `Authorization` header: a bearer
  token or API key always wins, and a script calling with one never touches
  the session. When the session holds a user, that user becomes
  `current_user` (the `:api` pipeline's `set_actor` picks it up) and the
  request must carry the session's CSRF token in `x-csrf-token`, whatever its
  method. The browser sends the cookie on its own, so the token is what shows
  the call comes from one of our pages: with reads checked too, a link that
  opens an API URL in a new tab, or a cross-site navigation that carries the
  cookie under `SameSite=Lax`, gets nothing. The Swagger UI page embeds that
  token and sends it on every call to its own origin.

  A request without the token, or with one from another session, is refused
  with 403. So is a guest's session (plan 072 phase 9): a guest has their
  pages under `/guest` and no API, and a few creates are open to any
  signed-in user (a saved search, an API key of one's own). A session that
  could not be read is a 503 and keeps its user (`AlterneraWeb.SessionUser`).
  Tests built with `Phoenix.ConnTest` skip the check, as they skip
  Plug's own (`:plug_skip_csrf_protection`).
  """

  @behaviour Plug

  require Logger

  alias Alternera.Accounts.GuestLogins
  alias AlterneraWeb.SessionUser

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if Plug.Conn.get_req_header(conn, "authorization") == [] do
      load_session_user(conn)
    else
      conn
    end
  end

  defp load_session_user(conn) do
    conn = SessionUser.load(conn)

    cond do
      is_nil(conn.assigns[:current_user]) -> conn
      GuestLogins.guest_only?(conn.assigns.current_user) -> refuse_guest(conn)
      valid_csrf_token?(conn) -> conn
      true -> refuse(conn)
    end
  end

  defp valid_csrf_token?(conn) do
    state =
      conn
      |> Plug.Conn.get_session("_csrf_token")
      |> Plug.CSRFProtection.dump_state_from_session()

    token = conn |> Plug.Conn.get_req_header("x-csrf-token") |> List.first()

    conn.private[:plug_skip_csrf_protection] == true or
      Plug.CSRFProtection.valid_state_and_csrf_token?(state, token)
  end

  defp refuse_guest(conn) do
    Logger.warning(
      "[ApiSessionAuth] refused #{conn.method} #{conn.request_path}: a guest's session"
    )

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(403, ~s({"error":"Guests have no API"}))
    |> Plug.Conn.halt()
  end

  defp refuse(conn) do
    Logger.warning(
      "[ApiSessionAuth] refused #{conn.method} #{conn.request_path}: " <>
        "session-authenticated call without a valid x-csrf-token"
    )

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(403, ~s({"error":"Invalid CSRF token"}))
    |> Plug.Conn.halt()
  end
end
