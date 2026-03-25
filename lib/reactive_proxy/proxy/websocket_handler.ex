defmodule ReactiveProxy.Proxy.WebSocketHandler do
  @moduledoc """
  Handles WebSocket connections through the proxy using mint_web_socket.
  Implements the WebSocketHandler behaviour for protocol upgrade and message handling.
  """
  require Logger

  alias Mint.HTTP
  alias Mint.WebSocket
  alias ReactiveProxy.Proxy.WebSocketRecorder
  alias ReactiveProxy.SSL.CertificateVerifier

  @type conn :: Mint.HTTP.t()
  @type websocket :: Mint.WebSocket.t()
  @type frame :: WebSocket.frame()

  @doc """
  Detect if an HTTP request is a WebSocket upgrade request.
  """
  def websocket_upgrade?(headers) do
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
  def upgrade_connection(
        client_socket,
        upstream_url,
        headers,
        db_session_id \\ nil,
        tenant_id \\ nil
      ) do
    session_id = generate_session_id()

    Logger.debug("Starting WebSocket upgrade to: #{upstream_url}")

    # Extract client's WebSocket key for response
    client_ws_key = get_header_value(headers, "sec-websocket-key")

    with {:ok, uri} <- parse_websocket_url(upstream_url),
         _ = Logger.debug("Parsed URI: #{inspect(uri)}"),
         {:ok, conn} <- establish_connection(uri, tenant_id),
         _ = Logger.debug("Mint connection established"),
         # Extensions are disabled — the proxy uses a single Mint.WebSocket state for both
         # directions, and permessage-deflate requires per-direction compression contexts.
         {:ok, conn, ref} <- send_upgrade_request(conn, uri, headers),
         _ = Logger.debug("Upgrade request sent, waiting for response..."),
         {:ok, conn, websocket, upstream_headers} <- await_upgrade_response(conn, ref) do
      Logger.debug("WebSocket upgrade successful!")

      # Generate the proper sec-websocket-accept header for the CLIENT
      client_accept_key = generate_accept_key(client_ws_key)

      # Build response headers for the client
      client_response_headers =
        [
          {"upgrade", "websocket"},
          {"connection", "Upgrade"},
          {"sec-websocket-accept", client_accept_key}
        ] ++ passthrough_ws_headers(upstream_headers)

      session = %{
        id: session_id,
        db_session_id: db_session_id || session_id,
        client_socket: client_socket,
        upstream_conn: conn,
        websocket: websocket,
        upstream_ref: ref,
        status: :connected,
        uri: uri,
        response_headers: client_response_headers
      }

      {:ok, session}
    else
      {:error, reason} = error ->
        Logger.warning("WebSocket upgrade failed: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Handle a WebSocket message from client.
  """
  def handle_client_message(session, message) do
    # Decode frames from client
    case WebSocket.decode(session.websocket, message) do
      {:ok, websocket, frames} ->
        session = %{session | websocket: websocket}

        Enum.reduce_while(frames, {:ok, session}, fn frame, {:ok, acc_session} ->
          case handle_frame_from_client(acc_session, frame) do
            {:ok, updated_session} ->
              {:cont, {:ok, updated_session}}

            {:close, code, reason} ->
              {:halt, {:close, code, reason}}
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
    # Decode frames from upstream
    case WebSocket.decode(session.websocket, message) do
      {:ok, websocket, frames} ->
        session = %{session | websocket: websocket}

        Enum.reduce_while(frames, {:ok, session}, fn frame, {:ok, acc_session} ->
          case handle_frame_from_upstream(acc_session, frame) do
            {:ok, updated_session} ->
              {:cont, {:ok, updated_session}}

            {:close, code, reason} ->
              {:halt, {:close, code, reason}}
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
    case WebSocket.encode(session.websocket, {:ping, ""}) do
      {:ok, websocket, data} ->
        # After WebSocket upgrade, send directly through the socket
        upstream_socket = Mint.HTTP.get_socket(session.upstream_conn)

        case send_to_socket(upstream_socket, data) do
          :ok ->
            {:ok, %{session | websocket: websocket}}

          {:error, reason} ->
            Logger.error("Failed to send ping: #{inspect(reason)}")
            {:error, reason, %{session | websocket: websocket}}
        end

      {:error, websocket, reason} ->
        Logger.error("Failed to encode ping: #{inspect(reason)}")
        {:error, reason, %{session | websocket: websocket}}
    end
  end

  @doc """
  Close a WebSocket connection.
  """
  def close_connection(session, code, reason) do
    # Close frames have already been forwarded in the raw bytes
    # We just need to clean up and record the closure

    # Close the upstream connection
    HTTP.close(session.upstream_conn)

    # Record session closure
    WebSocketRecorder.record_close(session.db_session_id, code, reason)

    {:ok, %{session | status: :closed}}
  end

  @doc """
  Get statistics for an active WebSocket session.
  """
  def get_session_stats(session_id) do
    WebSocketRecorder.get_session_stats(session_id)
  end

  @doc """
  Parse a WebSocket frame from binary data.
  """
  def parse_frame(data) do
    # Note: decode_frame is not available in mint_web_socket, using a simple parse
    case parse_frame_simple(data) do
      {:ok, frame, rest} ->
        {:ok, frame_to_message(frame), rest}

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

  defp establish_connection(uri, tenant_id) do
    # Use Mint to establish connection
    scheme = if uri.scheme == "wss", do: :https, else: :http
    port = uri.port || if scheme == :https, do: 443, else: 80

    with {:ok, t_opts} <- get_transport_opts(scheme, tenant_id, uri.host) do
      # Note: We force HTTP/1.1 for WebSocket connections because our current
      # websocket_loop implementation expects raw WebSocket frames, not HTTP/2 frames.
      HTTP.connect(scheme, uri.host, port,
        protocols: [:http1],
        transport_opts: t_opts
      )
    end
  end

  defp get_transport_opts(:https, tenant_id, hostname) do
    get_ssl_transport_opts(tenant_id, hostname)
  end

  defp get_transport_opts(_scheme, _tenant_id, _hostname) do
    {:ok, [timeout: 15_000]}
  end

  defp get_ssl_transport_opts(tenant_id, hostname)
       when is_binary(tenant_id) and is_binary(hostname) do
    case CertificateVerifier.get_ssl_options(tenant_id, hostname) do
      {:ok, ssl_opts} ->
        {:ok, ssl_opts ++ [{:timeout, 15_000}, {:versions, [:"tlsv1.3", :"tlsv1.2"]}]}

      {:error, reason} ->
        Logger.error(
          "WebSocket CertificateVerifier failed for tenant #{tenant_id}, host #{hostname}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp get_ssl_transport_opts(tenant_id, hostname) do
    Logger.error(
      "WebSocket connection to #{hostname} without tenant TLS settings " <>
        "(tenant_id=#{inspect(tenant_id)}) — refusing to connect. " <>
        "This is a security boundary violation: tenant_id and hostname must be binaries."
    )

    {:error, :missing_tenant_context}
  end

  # Extension negotiation disabled: proxy uses single Mint.WebSocket state for both
  # directions. Permessage-deflate needs per-direction states to avoid frame corruption.
  defp send_upgrade_request(conn, uri, headers) do
    path = uri.path || "/"
    query = if uri.query, do: "?#{uri.query}", else: ""
    full_path = "#{path}#{query}"

    # Prepare headers for upgrade request
    upgrade_headers = prepare_upgrade_headers(headers, uri.host)

    # Determine the WebSocket scheme based on the URI scheme
    ws_scheme = if uri.scheme == "wss", do: :wss, else: :ws

    # Use Mint.WebSocket.upgrade to send the upgrade request
    case WebSocket.upgrade(ws_scheme, conn, full_path, upgrade_headers, []) do
      {:ok, conn, ref} ->
        Logger.debug("WebSocket upgrade request sent with ref: #{inspect(ref)}")
        {:ok, conn, ref}

      {:error, _conn, reason} ->
        Logger.error("Failed to send WebSocket upgrade: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp await_upgrade_response(conn, ref) do
    # Get the socket from Mint connection
    socket = HTTP.get_socket(conn)

    # Wait for the upgrade response
    wait_for_upgrade(conn, ref, socket, 5000)
  end

  defp wait_for_upgrade(conn, ref, socket, timeout) do
    # Set socket to active mode to receive data
    set_socket_opts(socket, active: :once)

    receive do
      {tag, ^socket, data} when tag in [:tcp, :ssl] ->
        # Stream the data through Mint.WebSocket
        case WebSocket.stream(conn, {tag, socket, data}) do
          {:ok, conn, responses} ->
            case process_upgrade_responses(conn, ref, responses) do
              {:ok, conn, websocket, upstream_headers} ->
                {:ok, conn, websocket, upstream_headers}

              :continue ->
                # Need more data
                wait_for_upgrade(conn, ref, socket, timeout)

              {:error, reason} ->
                {:error, reason}
            end

          {:error, _conn, reason} ->
            Logger.error("Failed to stream upgrade response: #{inspect(reason)}")
            {:error, reason}
        end

      {tag, ^socket} when tag in [:tcp_closed, :ssl_closed] ->
        {:error, :connection_closed}

      {tag, ^socket, reason} when tag in [:tcp_error, :ssl_error] ->
        {:error, {:connection_error, reason}}
    after
      timeout ->
        {:error, :timeout}
    end
  end

  defp process_upgrade_responses(conn, ref, responses) do
    Enum.reduce_while(responses, :continue, fn
      {:status, ^ref, 101}, _acc ->
        {:cont, {:status, 101}}

      {:headers, ^ref, headers}, {:status, 101} ->
        Logger.debug("Got 101 response, creating WebSocket")

        case WebSocket.new(conn, ref, 101, headers) do
          {:ok, conn, websocket} ->
            {:halt, {:ok, conn, websocket, headers}}

          {:error, _conn, reason} ->
            Logger.error("Failed to create WebSocket: #{inspect(reason)}")
            {:halt, {:error, reason}}
        end

      {:status, ^ref, status}, _acc ->
        {:halt, {:error, {:bad_status, status}}}

      _response, acc ->
        {:cont, acc}
    end)
  end

  defp handle_frame_from_client(session, frame) do
    case frame do
      {:text, data} ->
        updated_session = forward_to_upstream(session, {:text, data})
        WebSocketRecorder.record_message(session.db_session_id, :client_to_server, :text, data)
        {:ok, updated_session}

      {:binary, data} ->
        updated_session = forward_to_upstream(session, {:binary, data})
        WebSocketRecorder.record_message(session.db_session_id, :client_to_server, :binary, data)
        {:ok, updated_session}

      {:ping, data} ->
        updated_session = forward_to_upstream(session, {:ping, data})
        {:ok, updated_session}

      {:pong, data} ->
        updated_session = forward_to_upstream(session, {:pong, data})
        {:ok, updated_session}

      {:close, code, reason} ->
        {:close, code, reason}

      _ ->
        {:ok, session}
    end
  end

  defp handle_frame_from_upstream(session, frame) do
    case frame do
      {:text, data} ->
        updated_session = forward_to_client(session, {:text, data})
        WebSocketRecorder.record_message(session.db_session_id, :server_to_client, :text, data)
        {:ok, updated_session}

      {:binary, data} ->
        updated_session = forward_to_client(session, {:binary, data})
        WebSocketRecorder.record_message(session.db_session_id, :server_to_client, :binary, data)
        {:ok, updated_session}

      {:ping, data} ->
        updated_session = forward_to_client(session, {:ping, data})
        {:ok, updated_session}

      {:pong, data} ->
        updated_session = forward_to_client(session, {:pong, data})
        {:ok, updated_session}

      {:close, code, reason} ->
        {:close, code, reason}

      _ ->
        {:ok, session}
    end
  end

  defp forward_to_upstream(session, frame) do
    # Encode and send to upstream through socket
    case WebSocket.encode(session.websocket, frame) do
      {:ok, websocket, data} ->
        upstream_socket = Mint.HTTP.get_socket(session.upstream_conn)

        case send_to_socket(upstream_socket, data) do
          :ok ->
            %{session | websocket: websocket}

          {:error, reason} ->
            Logger.error("Failed to forward to upstream: #{inspect(reason)}")
            %{session | websocket: websocket}
        end

      {:error, websocket, reason} ->
        Logger.error("Failed to encode frame for upstream: #{inspect(reason)}")
        %{session | websocket: websocket}
    end
  end

  defp forward_to_client(session, frame) do
    # Encode and send to client socket
    case WebSocket.encode(session.websocket, frame) do
      {:ok, websocket, data} ->
        send_to_socket(session.client_socket, data)
        %{session | websocket: websocket}

      {:error, websocket, reason} ->
        Logger.error("Failed to encode frame for client: #{inspect(reason)}")
        %{session | websocket: websocket}
    end
  end

  defp parse_websocket_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} = uri when scheme in ["ws", "wss"] ->
        {:ok, uri}

      _ ->
        {:error, :invalid_websocket_url}
    end
  end

  # Headers from the upstream 101 response that should be forwarded to the client.
  # Only subprotocol is safe to pass through; extensions are excluded until per-direction
  # WebSocket states are implemented (compression context is stateful per direction).
  @ws_passthrough_headers ["sec-websocket-protocol"]

  defp passthrough_ws_headers(upstream_headers) do
    # Mint normalizes upstream response header keys to lowercase already
    Enum.filter(upstream_headers, fn {key, _value} -> key in @ws_passthrough_headers end)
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
    if Enum.any?(filtered_headers, fn {name, _} -> String.downcase(name) == "host" end) do
      filtered_headers
    else
      [{"host", host} | filtered_headers]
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

  defp get_header_value(headers, name) when is_map(headers) do
    # Headers as a map - search for the key case-insensitively
    name_lower = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == name_lower, do: v
    end)
  end

  defp get_header_value(headers, name) when is_list(headers) do
    # Headers as a list of tuples - search case-insensitively
    name_lower = String.downcase(name)

    Enum.find_value(headers, fn
      {k, v} when is_binary(k) -> if String.downcase(k) == name_lower, do: v
      _ -> nil
    end)
  end

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  defp generate_accept_key(client_key) do
    # WebSocket protocol: SHA-1 hash of (client key + magic GUID), then base64 encode
    # See RFC 6455 Section 1.3
    magic_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    :crypto.hash(:sha, client_key <> magic_guid) |> Base.encode64()
  end

  # Helper to set socket options for either TCP or SSL socket
  defp set_socket_opts(socket, opts) when is_port(socket) do
    # Regular TCP socket (port)
    :inet.setopts(socket, opts)
  end

  defp set_socket_opts(socket, opts) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    # SSL socket (tuple with :sslsocket tag)
    :ssl.setopts(socket, opts)
  end

  # Helper to send data through either TCP or SSL socket
  defp send_to_socket(socket, data) when is_port(socket) do
    # Regular TCP socket (port)
    :gen_tcp.send(socket, data)
  end

  defp send_to_socket(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    # SSL socket (tuple with :sslsocket tag)
    :ssl.send(socket, data)
  end

  defp parse_frame_simple(data) do
    # Simple frame parsing implementation for basic frames
    <<_fin::1, _rsv::3, _opcode::4, _rest::binary>> = data
    {:ok, {:text, data}, <<>>}
  rescue
    _ -> {:error, :invalid_frame}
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
