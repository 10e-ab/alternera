defmodule AlterneraWeb.Plugs.DatabaseOffline do
  @moduledoc """
  Answers an API call with 503 while the health check says that the database
  is away (`Proxy.DatabaseHealth`, with the installation's Database offline
  mode on): what the call would read or write is not there, and without this
  it waits for a connection until it times out. The body says so, and
  `Retry-After` when to ask again.

  A route that needs no database is let through: one that carries
  `private: %{works_offline: true}` in the router (the status of the node and
  of its connections). Its API key is then checked against the copy in memory
  (`Plugs.CachedApiKeyAuth`).

  A database that answers but cannot save (`:cannot_save`) is asked for what is
  read, and any other method is answered with 503 too, unless its route saves
  nothing and carries `private: %{saves_nothing: true}`.

  `/mcp` is not behind this plug: a session stays up, and each call is
  answered in the protocol's own terms (`Plugs.McpNormalizeInput`).
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Alternera.Proxy.DatabaseHealth

  @message "The database is offline. Try again when it is back: only the status endpoints answer until then."
  @read_only "The database is read-only: everything can be read, but no changes can be saved. Try again later."
  @retry_after_s "30"

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{private: %{works_offline: true}} = conn, _opts), do: conn

  def call(conn, _opts) do
    cond do
      DatabaseHealth.offline?() -> refuse(conn, @message)
      saves?(conn) and DatabaseHealth.cannot_save?() -> refuse(conn, @read_only)
      true -> conn
    end
  end

  defp saves?(%{private: %{saves_nothing: true}}), do: false
  defp saves?(conn), do: conn.method not in ["GET", "HEAD", "OPTIONS"]

  defp refuse(conn, message) do
    Logger.warning("[API] #{conn.method} #{conn.request_path} answered 503: #{message}")

    conn
    |> put_resp_header("retry-after", @retry_after_s)
    |> put_resp_content_type("application/json")
    |> send_resp(503, Jason.encode!(%{error: message}))
    |> halt()
  end
end
