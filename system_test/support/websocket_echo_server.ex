defmodule AlterneraProxy.SystemTest.WebSocketEchoServer do
  @moduledoc """
  A simple WebSocket echo server for system tests that need concurrent connections.

  Uses Bandit + WebSock directly instead of TestServer, which only supports
  one WebSocket connection per registered route.

  ## Usage

      {:ok, port} = WebSocketEchoServer.start()
      # Connect multiple WebSocket clients to ws://localhost:{port}/ws
      WebSocketEchoServer.stop()
  """

  require Logger

  def start(opts \\ []) do
    port = Keyword.get(opts, :port, 0)
    compress = Keyword.get(opts, :compress, false)

    # Store compress flag for Router to read
    :persistent_term.put({__MODULE__, :compress}, compress)

    case Bandit.start_link(
           plug: __MODULE__.Router,
           port: port,
           startup_log: false,
           thousand_island_options: [num_acceptors: 10]
         ) do
      {:ok, pid} ->
        {:ok, {_ip, actual_port}} = ThousandIsland.listener_info(pid)

        Logger.info("[WebSocketEchoServer] Started on port #{actual_port}")
        :persistent_term.put({__MODULE__, :pid}, pid)
        {:ok, actual_port}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def stop do
    case :persistent_term.get({__MODULE__, :pid}, nil) do
      nil -> :ok

      pid ->
        try do
          ThousandIsland.stop(pid)
        catch
          :exit, _ -> :ok
        after
          :persistent_term.erase({__MODULE__, :pid})
          :persistent_term.erase({__MODULE__, :compress})
        end
    end
  end

  defmodule Router do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/ws" do
      # Echo back requested subprotocol if provided
      conn =
        case Plug.Conn.get_req_header(conn, "sec-websocket-protocol") do
          [protocols | _] ->
            first = protocols |> String.split(",") |> List.first() |> String.trim()
            Plug.Conn.put_resp_header(conn, "sec-websocket-protocol", first)

          [] ->
            conn
        end

      compress = :persistent_term.get({AlterneraProxy.SystemTest.WebSocketEchoServer, :compress}, false)
      ws_opts = if compress, do: [compress: true], else: []

      conn
      |> WebSockAdapter.upgrade(AlterneraProxy.SystemTest.WebSocketEchoServer.Handler, [], ws_opts)
      |> halt()
    end

    get "/ws-compress" do
      # WebSocket with permessage-deflate compression enabled
      conn =
        case Plug.Conn.get_req_header(conn, "sec-websocket-protocol") do
          [protocols | _] ->
            first = protocols |> String.split(",") |> List.first() |> String.trim()
            Plug.Conn.put_resp_header(conn, "sec-websocket-protocol", first)

          [] ->
            conn
        end

      conn
      |> WebSockAdapter.upgrade(
        AlterneraProxy.SystemTest.WebSocketEchoServer.Handler,
        [],
        compress: true
      )
      |> halt()
    end

    match _ do
      send_resp(conn, 404, "Not found")
    end
  end

  defmodule Handler do
    @behaviour WebSock

    @impl true
    def init(_opts), do: {:ok, %{}}

    @impl true
    def handle_in({message, [opcode: :text]}, state) do
      {:push, {:text, message}, state}
    end

    def handle_in({message, [opcode: :binary]}, state) do
      {:push, {:binary, message}, state}
    end

    @impl true
    def handle_info(_msg, state), do: {:ok, state}

    @impl true
    def terminate(_reason, _state), do: :ok
  end
end
