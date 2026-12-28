defmodule AlterneraWeb.Plugs.ReturnTo do
  @moduledoc """
  Remembers the page a browser was sent to sign in from, so that
  `AuthController.success/4` can bring it back there.

  The answer decides, not the route: when a GET of a LiveView page is
  answered with a redirect to `/sign-in`, whether the page's `on_mount`
  (`LiveUserAuth`, `GuestAuth`) or a plug (`RequireSuperAdmin`,
  `RequireOperator`) sent it, the page's path and query go into the session
  as `:return_to`. The address is taken from the request itself, never from a
  parameter, so it can only be one of this application's own.

  Left out are the pages on the way in, the "turned off" pages, which say
  so whether it still holds or not (`@not_remembered`), and everything that is
  not a page: a picture or a background fetch must not replace the page the
  person asked for, and a download would leave them on the sign-in form.

  Goes after `:fetch_session` in a browser pipeline: callbacks run last
  registered first, so this one still gets its value into the cookie.
  """

  import Plug.Conn

  @not_remembered ["change-password", "password-reset", "reset", "setup", "sign-in", "turned-off"]

  # The session is a cookie, which a browser refuses above 4096 bytes and
  # Plug raises on. Encrypted and encoded, this many bytes leave room for the
  # rest of the session. A longer address keeps its path only.
  @max_bytes 1800

  def init(opts), do: opts

  def call(%Plug.Conn{method: "GET", private: %{phoenix_live_view: _}} = conn, _opts) do
    if page?(conn) and remembered?(conn.path_info),
      do: register_before_send(conn, &remember/1),
      else: conn
  end

  def call(conn, _opts), do: conn

  @doc """
  Where a user goes after signing in: the remembered page, or their start
  page. A guest has only the pages under `/guest`.
  """
  @spec after_sign_in(Plug.Conn.t(), boolean()) :: String.t()
  def after_sign_in(conn, guest?) do
    return_to = get_session(conn, :return_to)

    cond do
      not guest? -> return_to || "/monitor"
      is_binary(return_to) and guest_page?(return_to) -> return_to
      true -> "/guest"
    end
  end

  defp guest_page?(address),
    do: match?(["guest" | _], address |> String.split("?") |> hd() |> Path.split() |> tl())

  defp remembered?(["guest", "turned-off"]), do: false
  defp remembered?(path_info), do: List.first(path_info) not in @not_remembered

  # A browser asks for a page with `text/html`; for a picture or a fetch it
  # does not.
  defp page?(conn),
    do: conn |> get_req_header("accept") |> Enum.any?(&String.contains?(&1, "text/html"))

  defp remember(%Plug.Conn{status: 302} = conn) do
    with ["/sign-in"] <- get_resp_header(conn, "location"),
         address when is_binary(address) <- address(conn) do
      put_session(conn, :return_to, address)
    else
      _ -> conn
    end
  end

  defp remember(conn), do: conn

  # Browsers leave a backslash in a query as it is, and `redirect/2` raises
  # on one anywhere, so it is encoded. What `redirect/2` would refuse all the
  # same (a path that starts with `//` names another host) is not remembered.
  defp address(conn) do
    query = String.replace(conn.query_string, "\\", "%5C")
    full = if query == "", do: conn.request_path, else: conn.request_path <> "?" <> query

    [full, conn.request_path]
    |> Enum.filter(&(byte_size(&1) <= @max_bytes))
    |> Enum.find(&(Phoenix.URL.classify_local_path(&1) == :ok))
  end
end
