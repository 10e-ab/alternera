# WebSocket mock server for load testing
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.WebSocketMockServer.Handler do
  @moduledoc """
  WebSocket upgrade handler for Bandit.
  Upgrades HTTP connections to WebSocket and handles echo behavior.
  Supports large payload generation for throughput testing.
  """

  @behaviour WebSock

  # Same repeating 16-byte pattern as the HTTP mock server
  @payload_pattern <<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15>>
  # Send large payloads in 1MB binary frames
  @chunk_size 1_048_576

  @doc """
  Plug for handling WebSocket upgrade and health check.
  """
  def call(conn, _opts) do
    case conn.request_path do
      "/health" ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{status: "healthy"}))

      _ ->
        # Upgrade to WebSocket for any path
        conn
        |> WebSockAdapter.upgrade(__MODULE__, %{}, timeout: 120_000)
        |> handle_upgrade_result()
    end
  end

  defp handle_upgrade_result(%Plug.Conn{state: :upgraded} = conn), do: conn

  defp handle_upgrade_result({:error, reason}) do
    raise "WebSocket upgrade failed: #{inspect(reason)}"
  end

  defp handle_upgrade_result(conn) when is_struct(conn, Plug.Conn), do: conn

  # WebSock callbacks

  @impl WebSock
  def init(_opts) do
    {:ok, %{message_count: 0}}
  end

  @impl WebSock
  def handle_in({text, [opcode: :text]}, state) do
    new_count = state.message_count + 1

    case text do
      "payload:" <> size_str ->
        # Large payload request: generate and send binary data in 1MB frames
        size_bytes = String.to_integer(size_str)
        frames = generate_payload_frames(size_bytes)
        {:reply, :ok, frames, %{state | message_count: new_count}}

      _ ->
        # Echo text messages back
        {:reply, :ok, {:text, text}, %{state | message_count: new_count}}
    end
  end

  @impl WebSock
  def handle_in({data, [opcode: :binary]}, state) do
    # Echo binary messages back
    new_count = state.message_count + 1
    {:reply, :ok, {:binary, data}, %{state | message_count: new_count}}
  end

  # Generate binary payload frames of up to @chunk_size each.
  # Uses the same repeating 16-byte pattern as the HTTP mock server
  # for SHA256 integrity verification.
  defp generate_payload_frames(size_bytes) do
    chunk = :binary.copy(@payload_pattern, div(@chunk_size, byte_size(@payload_pattern)))

    full_chunks = div(size_bytes, @chunk_size)
    remaining = rem(size_bytes, @chunk_size)

    frames =
      if full_chunks > 0 do
        for _ <- 1..full_chunks, do: {:binary, chunk}
      else
        []
      end

    if remaining > 0 do
      frames ++ [{:binary, binary_part(chunk, 0, remaining)}]
    else
      frames
    end
  end

  @impl WebSock
  def handle_control({:ping, data}, state) do
    # Respond to ping with pong
    {:reply, :ok, {:pong, data}, state}
  end

  @impl WebSock
  def handle_control({:pong, _data}, state) do
    # Ignore pong
    {:ok, state}
  end

  @impl WebSock
  def handle_info(_message, state) do
    {:ok, state}
  end

  @impl WebSock
  def terminate(_reason, _state) do
    :ok
  end
end

defmodule LoadTest.WebSocketMockServer.Router do
  @moduledoc """
  Simple Plug router for WebSocket mock servers.
  Delegates all requests to the WebSocket handler.
  """

  use Plug.Builder

  alias LoadTest.WebSocketMockServer.Handler

  plug :call_handler

  defp call_handler(conn, _opts) do
    Handler.call(conn, [])
  end
end

defmodule LoadTest.WebSocketMockServer do
  @moduledoc """
  Starts WebSocket mock servers for load testing.
  Uses Bandit with WebSock for WebSocket support.
  """

  alias LoadTest.MockServer.CertGenerator

  @default_num_ports 100
  @default_base_port 19_800

  def start(opts \\ []) do
    base_port = opts[:base_port] || @default_base_port
    num_ports = opts[:num_ports] || @default_num_ports
    tls? = Keyword.get(opts, :tls, false)

    tls_opts =
      if tls? do
        case CertGenerator.ensure_certs() do
          {:ok, key_path, cert_path} ->
            [scheme: :https, certfile: cert_path, keyfile: key_path]

          {:error, reason} ->
            raise "WebSocket TLS mock server cert generation failed: #{inspect(reason)}"
        end
      else
        [scheme: :http]
      end

    results =
      Enum.map(0..(num_ports - 1), fn offset ->
        port = base_port + offset

        bandit_opts =
          [
            port: port,
            plug: LoadTest.WebSocketMockServer.Router,
            startup_log: false,
            thousand_island_options: [num_acceptors: 100]
          ] ++ tls_opts

        case Bandit.start_link(bandit_opts) do
          {:ok, pid} -> {:ok, {port, pid}}
          {:error, reason} -> {:error, {port, reason}}
        end
      end)

    successes = Enum.filter(results, &match?({:ok, _}, &1))
    ports = Enum.map(successes, fn {:ok, {port, _}} -> port end)

    label = if tls?, do: "WebSocket TLS", else: "WebSocket"

    IO.puts(
      "✅ Started #{length(successes)} #{label} mock servers (ports #{base_port}-#{base_port + num_ports - 1})"
    )

    {:ok, ports}
  end

  def default_base_port, do: @default_base_port
  def default_num_ports, do: @default_num_ports
end
