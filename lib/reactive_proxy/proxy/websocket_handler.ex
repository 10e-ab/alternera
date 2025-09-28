defmodule ReactiveProxy.Proxy.WebSocketHandler do
  @moduledoc """
  Handles WebSocket connections through the proxy using mint_web_socket.
  Implements the WebSocketHandler behaviour for protocol upgrade and message handling.
  """
  require Logger

  alias Mint.WebSocket
  alias Mint.HTTP
  alias ReactiveProxy.Proxy.WebSocketRecorder

  @type conn :: Mint.HTTP.t()
  @type websocket :: Mint.WebSocket.t()
  @type frame :: WebSocket.frame()

  @doc """
  Detect if an HTTP request is a WebSocket upgrade request.
  """
  def is_websocket_upgrade?(headers) do
    headers = normalize_headers(headers)

    connection = get_header_value(headers, "connection")
    upgrade = get_header_value(headers, "upgrade")
    ws_version = get_header_value(headers, "sec-websocket-version")
    ws_key = get_header_value(headers, "sec-websocket-key")

    connection != nil and
      String.downcase(connection) =~ "upgrade" and
      upgrade != nil and
      String.downcase(upgrade) == "websocket" and
      ws_version != nil and
      ws_key != nil
  end

  @doc """
  Initiate a WebSocket connection upgrade.
  """
  def upgrade_connection(client_socket, upstream_url, headers, db_session_id \\ nil) do
    session_id = generate_session_id()

    Logger.debug("Starting WebSocket upgrade to: #{upstream_url}")

    with {:ok, uri} <- parse_websocket_url(upstream_url),
         _ = Logger.debug("Parsed URI: #{inspect(uri)}"),
         {:ok, conn} <- establish_connection(uri),
         _ = Logger.debug("Connection established"),
         {:ok, conn, ref, ws_key} <- send_upgrade_request(conn, uri, headers),
         _ = Logger.debug("Upgrade request sent with key: #{ws_key}, waiting for response..."),
         {:ok, conn, websocket, response} <- await_upgrade_response(conn, ref, ws_key) do
      Logger.debug("WebSocket upgrade successful!")

      session = %{
        id: session_id,
        db_session_id: db_session_id || session_id,
        client_socket: client_socket,
        upstream_conn: conn,
        websocket: websocket,
        status: :connected,
        uri: uri,
        ref: ref,
        response_headers: response.headers
      }

      {:ok, session}
    else
      {:error, reason} = error ->
        Logger.error("WebSocket upgrade failed at step: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Handle a WebSocket message from client.
  """
  def handle_client_message(session, message) do
    case WebSocket.decode(session.websocket, message) do
      {:ok, websocket, frames} ->
        session = %{session | websocket: websocket}

        Enum.reduce_while(frames, {:ok, session}, fn frame, {:ok, acc_session} ->
          case handle_frame_from_client(acc_session, frame) do
            {:ok, updated_session} ->
              {:cont, {:ok, updated_session}}

            {:close, code, reason} ->
              {:halt, {:close, code, reason}}

            {:error, _} = error ->
              {:halt, error}
          end
        end)

      {:error, _websocket, reason} ->
        Logger.error("Failed to decode client message: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Handle a WebSocket message from upstream.
  """
  def handle_upstream_message(session, message) do
    case WebSocket.decode(session.websocket, message) do
      {:ok, websocket, frames} ->
        session = %{session | websocket: websocket}

        Enum.reduce_while(frames, {:ok, session}, fn frame, {:ok, acc_session} ->
          case handle_frame_from_upstream(acc_session, frame) do
            {:ok, updated_session} ->
              {:cont, {:ok, updated_session}}

            {:close, code, reason} ->
              {:halt, {:close, code, reason}}

            {:error, _} = error ->
              {:halt, error}
          end
        end)

      {:error, _websocket, reason} ->
        Logger.error("Failed to decode upstream message: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Send a ping frame to the upstream server.
  """
  def send_ping(session) do
    ping_frame = WebSocket.encode(session.websocket, {:ping, ""})

    case Mint.HTTP.stream(session.upstream_conn, ping_frame) do
      {:ok, conn, _responses} ->
        {:ok, %{session | upstream_conn: conn}}

      {:error, _conn, reason} ->
        Logger.error("Failed to send ping: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Close a WebSocket connection.
  """
  def close_connection(session, code, reason) do
    close_frame = WebSocket.encode(session.websocket, {:close, code, reason})

    # Send close frame to upstream
    case HTTP.stream(session.upstream_conn, close_frame) do
      {:ok, conn, _responses} ->
        # Send close frame to client
        :gen_tcp.send(session.client_socket, close_frame)

        # Close the upstream connection
        {:ok, _conn} = HTTP.close(conn)

        # Record session closure
        WebSocketRecorder.record_close(session.db_session_id, code, reason)

        {:ok, %{session | status: :closed}}

      {:error, conn, reason} ->
        Logger.error("Failed to send close frame: #{inspect(reason)}")
        HTTP.close(conn)
        {:ok, %{session | status: :closed}}
    end
  end

  @doc """
  Get statistics for an active WebSocket session.
  """
  def get_session_stats(session_id) do
    WebSocketRecorder.get_session_stats(session_id)
  end

  @doc """
  List all active WebSocket sessions.
  """
  def list_active_sessions() do
    WebSocketRecorder.list_active_sessions()
  end

  @doc """
  Parse a WebSocket frame from binary data.
  """
  def parse_frame(data) do
    # Note: decode_frame is not available in mint_web_socket, using a simple parse
    case parse_frame_simple(data) do
      {:ok, frame, rest} ->
        {:ok, frame_to_message(frame), rest}

      {:incomplete, bytes_needed} ->
        {:incomplete, bytes_needed}

      error ->
        error
    end
  end

  @doc """
  Build a WebSocket frame from message data.
  """
  def build_frame(type, payload) do
    frame =
      case type do
        :text -> {:text, payload}
        :binary -> {:binary, payload}
        :ping -> {:ping, payload}
        :pong -> {:pong, payload}
        :close -> {:close, 1000, payload}
        _ -> {:text, payload}
      end

    # Note: encode_frame is not available, returning the frame tuple
    {:ok, frame}
  end

  # Private functions

  defp establish_connection(uri) do
    scheme = if uri.scheme == "wss", do: :https, else: :http
    port = uri.port || if scheme == :https, do: 443, else: 80

    HTTP.connect(scheme, uri.host, port)
  end

  defp send_upgrade_request(conn, uri, headers) do
    path = uri.path || "/"
    query = if uri.query, do: "?#{uri.query}", else: ""
    full_path = "#{path}#{query}"

    headers = prepare_upgrade_headers(headers, uri.host)

    # Extract the WebSocket key for verification
    ws_key = get_header_value(headers, "sec-websocket-key")

    # Use Mint.WebSocket.upgrade to send the WebSocket upgrade request
    # This ensures the key is properly stored for validation
    scheme = if uri.scheme == "wss", do: :wss, else: :ws

    case WebSocket.upgrade(scheme, conn, full_path, headers, []) do
      {:ok, conn, ref} ->
        Logger.debug("WebSocket upgrade request sent with ref: #{inspect(ref)}")
        {:ok, conn, ref, ws_key}

      {:error, _conn, reason} ->
        Logger.error("Failed to send WebSocket upgrade: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp await_upgrade_response(conn, ref, ws_key) do
    # With Mint, we need to actively receive data from the socket
    socket = HTTP.get_socket(conn)

    case wait_for_upgrade_response(conn, ref, ws_key, socket, 5000) do
      {:ok, conn, websocket, response} ->
        {:ok, conn, websocket, response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp wait_for_upgrade_response(conn, ref, ws_key, socket, timeout) do
    start_time = System.monotonic_time(:millisecond)
    do_wait_for_upgrade(conn, ref, ws_key, socket, timeout, start_time)
  end

  defp do_wait_for_upgrade(conn, ref, ws_key, socket, timeout, start_time) do
    elapsed = System.monotonic_time(:millisecond) - start_time
    remaining = timeout - elapsed

    if remaining <= 0 do
      {:error, :timeout}
    else
      # Set socket to active mode to receive data
      :inet.setopts(socket, active: :once)

      receive do
        {tag, ^socket, data} when tag in [:tcp, :ssl] ->
          # Use Mint.WebSocket.stream for WebSocket upgrades
          case WebSocket.stream(conn, {tag, socket, data}) do
            {:ok, conn, responses} ->
              case handle_upgrade_responses(conn, ref, ws_key, responses) do
                {:ok, conn, websocket, response} ->
                  {:ok, conn, websocket, response}

                {:error, :no_upgrade} ->
                  # Continue waiting for more responses
                  do_wait_for_upgrade(conn, ref, ws_key, socket, timeout, start_time)

                other ->
                  other
              end

            {:error, _conn, reason} ->
              Logger.error("Failed to stream response: #{inspect(reason)}")
              {:error, reason}
          end

        {tag, ^socket} when tag in [:tcp_closed, :ssl_closed] ->
          {:error, :connection_closed}

        {tag, ^socket, reason} when tag in [:tcp_error, :ssl_error] ->
          {:error, {:connection_error, reason}}
      after
        remaining ->
          {:error, :timeout}
      end
    end
  end

  defp handle_upgrade_responses(conn, ref, ws_key, responses) do
    Logger.debug("Received upgrade responses: #{inspect(responses)}")

    Enum.reduce_while(responses, {:error, :no_upgrade}, fn
      {:status, ^ref, status_code}, _acc ->
        Logger.debug("Got status: #{status_code}")

        if status_code == 101 do
          {:cont, {:status, 101}}
        else
          {:halt, {:error, {:bad_status, status_code}}}
        end

      {:headers, ^ref, headers}, {:status, 101} ->
        Logger.debug("Got headers with 101 status, creating WebSocket")
        Logger.debug("Response headers: #{inspect(headers)}")
        Logger.debug("WebSocket key was: #{ws_key}")

        # mint_web_socket uses new/4 with the correct signature
        case WebSocket.new(conn, ref, 101, headers) do
          {:ok, conn, websocket} ->
            {:halt, {:ok, conn, websocket, %{status: 101, headers: headers}}}

          {:error, _conn, reason} ->
            Logger.error("Failed to create WebSocket: #{inspect(reason)}")
            # Log the expected vs actual for debugging
            expected_accept =
              :crypto.hash(:sha, ws_key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
              |> Base.encode64()

            actual_accept =
              Enum.find_value(headers, fn
                {"sec-websocket-accept", value} -> value
                _ -> nil
              end)

            Logger.error("Expected Sec-WebSocket-Accept: #{expected_accept}")
            Logger.error("Actual Sec-WebSocket-Accept: #{actual_accept}")
            {:halt, {:error, reason}}

          {:error, reason} ->
            Logger.error("Failed to create WebSocket: #{inspect(reason)}")
            {:halt, {:error, reason}}
        end

      response, acc ->
        Logger.debug("Got other response: #{inspect(response)}")
        {:cont, acc}
    end)
  end

  defp handle_frame_from_client(session, frame) do
    case frame do
      {:text, data} ->
        forward_to_upstream(session, {:text, data})
        WebSocketRecorder.record_message(session.db_session_id, :client_to_server, :text, data)
        {:ok, session}

      {:binary, data} ->
        forward_to_upstream(session, {:binary, data})
        WebSocketRecorder.record_message(session.db_session_id, :client_to_server, :binary, data)
        {:ok, session}

      {:ping, data} ->
        forward_to_upstream(session, {:ping, data})
        {:ok, session}

      {:pong, data} ->
        forward_to_upstream(session, {:pong, data})
        {:ok, session}

      {:close, code, reason} ->
        {:close, code, reason}

      _ ->
        {:ok, session}
    end
  end

  defp handle_frame_from_upstream(session, frame) do
    case frame do
      {:text, data} ->
        forward_to_client(session, {:text, data})
        WebSocketRecorder.record_message(session.db_session_id, :server_to_client, :text, data)
        {:ok, session}

      {:binary, data} ->
        forward_to_client(session, {:binary, data})
        WebSocketRecorder.record_message(session.db_session_id, :server_to_client, :binary, data)
        {:ok, session}

      {:ping, data} ->
        forward_to_client(session, {:ping, data})
        {:ok, session}

      {:pong, data} ->
        forward_to_client(session, {:pong, data})
        {:ok, session}

      {:close, code, reason} ->
        {:close, code, reason}

      _ ->
        {:ok, session}
    end
  end

  defp forward_to_upstream(session, frame) do
    encoded = WebSocket.encode(session.websocket, frame)

    case HTTP.stream(session.upstream_conn, encoded) do
      {:ok, conn, _responses} ->
        %{session | upstream_conn: conn}

      {:error, conn, reason} ->
        Logger.error("Failed to forward to upstream: #{inspect(reason)}")
        %{session | upstream_conn: conn}
    end
  end

  defp forward_to_client(session, frame) do
    encoded = WebSocket.encode(session.websocket, frame)
    :gen_tcp.send(session.client_socket, encoded)
    session
  end

  defp parse_websocket_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} = uri when scheme in ["ws", "wss"] ->
        {:ok, uri}

      _ ->
        {:error, :invalid_websocket_url}
    end
  end

  defp prepare_upgrade_headers(headers, host) do
    # Convert Map headers to list if needed
    headers =
      case headers do
        headers when is_map(headers) ->
          Enum.map(headers, fn {k, v} -> {k, v} end)

        headers when is_list(headers) ->
          headers
      end

    # Normalize all headers to lowercase keys
    headers = normalize_headers(headers)

    # IMPORTANT: Mint.WebSocket.upgrade automatically adds these headers:
    # - "upgrade": "websocket"
    # - "connection": "upgrade"
    # - "sec-websocket-version": "13"
    # - "sec-websocket-key": <generated>
    # - "sec-websocket-extensions": <if provided>
    #
    # We must NOT include them or they'll be duplicated!

    # Filter out headers that Mint.WebSocket will add
    headers_to_skip = [
      "upgrade",
      "connection",
      "sec-websocket-version",
      "sec-websocket-key",
      "sec-websocket-extensions"
    ]

    # Keep only headers that won't be duplicated
    filtered_headers =
      Enum.reject(headers, fn {name, _value} ->
        String.downcase(name) in headers_to_skip
      end)

    # Always include Host header
    if not Enum.any?(filtered_headers, fn {name, _} -> String.downcase(name) == "host" end) do
      [{"host", host} | filtered_headers]
    else
      filtered_headers
    end
  end

  defp normalize_headers(headers) do
    Enum.map(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        {String.downcase(name), value}

      {name, value} when is_atom(name) ->
        {Atom.to_string(name) |> String.downcase(), to_string(value)}

      header ->
        header
    end)
  end

  defp get_header_value(headers, name) do
    name = String.downcase(name)

    case List.keyfind(headers, name, 0) do
      {^name, value} -> value
      _ -> nil
    end
  end

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  defp generate_websocket_key do
    :crypto.strong_rand_bytes(16) |> Base.encode64()
  end

  defp parse_frame_simple(data) do
    # Simple frame parsing implementation for basic frames
    try do
      <<_fin::1, _rsv::3, _opcode::4, _rest::binary>> = data
      {:ok, {:text, data}, <<>>}
    rescue
      _ -> {:error, :invalid_frame}
    end
  end

  defp frame_to_message(frame) do
    case frame do
      {:text, data} ->
        %{type: :text, payload: data, compressed: false, timestamp: DateTime.utc_now()}

      {:binary, data} ->
        %{type: :binary, payload: data, compressed: false, timestamp: DateTime.utc_now()}

      {:ping, data} ->
        %{type: :ping, payload: data, compressed: false, timestamp: DateTime.utc_now()}

      {:pong, data} ->
        %{type: :pong, payload: data, compressed: false, timestamp: DateTime.utc_now()}

      {:close, code, reason} ->
        %{
          type: :close,
          payload: reason,
          compressed: false,
          timestamp: DateTime.utc_now(),
          code: code
        }

      _ ->
        %{type: :unknown, payload: "", compressed: false, timestamp: DateTime.utc_now()}
    end
  end
end
