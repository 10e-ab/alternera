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

    # Check if client wants compression
    client_wants_compression? = client_wants_compression?(headers)

    with {:ok, uri} <- parse_websocket_url(upstream_url),
         _ = Logger.debug("Parsed URI: #{inspect(uri)}"),
         {:ok, conn} <- establish_connection(uri, tenant_id),
         _ = Logger.debug("Mint connection established"),
         {:ok, conn, ref} <-
           send_upgrade_request(conn, uri, headers, client_wants_compression?),
         _ = Logger.debug("Upgrade request sent, waiting for response..."),
         {:ok, conn, upstream_websocket, upstream_headers} <-
           await_upgrade_response(conn, ref) do
      Logger.debug("WebSocket upgrade successful!")

      # Build per-direction websocket states; compression_active? is returned
      # by build_client_websocket so we don't need to read upstream_websocket.extensions
      # directly here (that internal field is already documented in build_client_websocket).
      {client_websocket, compression_active?} = build_client_websocket(upstream_websocket)

      if compression_active? do
        Logger.debug("WebSocket permessage-deflate compression negotiated")
      end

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
        upstream_websocket: upstream_websocket,
        client_websocket: client_websocket,
        compression_active?: compression_active?,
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
    # Decode frames from client using client_websocket
    case WebSocket.decode(session.client_websocket, message) do
      {:ok, client_websocket, frames} ->
        session = %{session | client_websocket: client_websocket}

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
    # Decode frames from upstream using upstream_websocket
    case WebSocket.decode(session.upstream_websocket, message) do
      {:ok, upstream_websocket, frames} ->
        session = %{session | upstream_websocket: upstream_websocket}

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
    case WebSocket.encode(session.upstream_websocket, {:ping, ""}) do
      {:ok, upstream_websocket, data} ->
        # After WebSocket upgrade, send directly through the socket
        upstream_socket = Mint.HTTP.get_socket(session.upstream_conn)

        case send_to_socket(upstream_socket, data) do
          :ok ->
            {:ok, %{session | upstream_websocket: upstream_websocket}}

          {:error, reason} ->
            Logger.error("Failed to send ping: #{inspect(reason)}")
            {:error, reason, %{session | upstream_websocket: upstream_websocket}}
        end

      {:error, upstream_websocket, reason} ->
        Logger.error("Failed to encode ping: #{inspect(reason)}")
        {:error, reason, %{session | upstream_websocket: upstream_websocket}}
    end
  end

  @doc """
  Close a WebSocket connection.
  """
  def close_connection(session, code, reason) do
    # Close frames have already been forwarded in the raw bytes
    # We just need to clean up and record the closure

    # Clean up zlib streams to prevent memory leaks
    cleanup_zlib_streams(session)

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

  @doc """
  Encode a frame for sending to the client (server-mode: unmasked, with compression).
  Uses Mint.WebSocket.encode/2 for the extension pipeline, then strips the mask.

  NOTE: `unmask_frame` treats the full encoded iodata as a single frame binary.
  This is safe because one `WebSocket.encode/2` call always produces exactly one
  frame; if that ever changes this function would need to be updated to handle
  multi-frame iodata.
  """
  def server_encode(client_websocket, frame) do
    case WebSocket.encode(client_websocket, frame) do
      {:ok, websocket, data} ->
        {:ok, websocket, unmask_frame(IO.iodata_to_binary(data))}

      {:error, websocket, reason} ->
        {:error, websocket, reason}
    end
  end

  # Private functions

  # Build a client-facing Mint.WebSocket struct with PerMessageDeflate initialized
  # with swapped params (inflate uses client_max_window_bits, deflate uses
  # server_max_window_bits) since the proxy acts as server to the client.
  #
  # ⚠️  WARNING: This function accesses internal (non-public) fields of
  # %Mint.WebSocket{} and %Mint.WebSocket.PerMessageDeflate{} — specifically
  # `inflate`, `deflate`, `inflate_takeover?`, `deflate_takeover?`, `extensions`,
  # and `state`. These fields are not part of any documented public API and may
  # change in any mint_web_socket release without a semver-breaking version bump.
  #
  # Tested against mint_web_socket 0.6.0 (see mix.lock). Before running
  # `mix deps.update mint_web_socket`, verify that the struct layout is unchanged.
  # Returns {client_websocket, compression_active?} so callers do not need to
  # read upstream_websocket.extensions directly.
  defp build_client_websocket(upstream_websocket) do
    case upstream_websocket.extensions do
      [] ->
        {%Mint.WebSocket{}, false}

      [%{module: Mint.WebSocket.PerMessageDeflate, params: params} = ext | _] ->
        client_bits = get_window_bits(params, "client_max_window_bits", 15)
        server_bits = get_window_bits(params, "server_max_window_bits", 15)

        inflate_z = :zlib.open()
        :ok = :zlib.inflateInit(inflate_z, -client_bits)

        deflate_z = :zlib.open()

        :ok =
          :zlib.deflateInit(
            deflate_z,
            :best_compression,
            :deflated,
            -server_bits,
            8,
            :default
          )

        client_state = %Mint.WebSocket.PerMessageDeflate{
          inflate: inflate_z,
          deflate: deflate_z,
          inflate_takeover?: get_deflate_takeover(params, "client_no_context_takeover"),
          deflate_takeover?: get_deflate_takeover(params, "server_no_context_takeover")
        }

        {%Mint.WebSocket{extensions: [%{ext | state: client_state}]}, true}

      _other ->
        {%Mint.WebSocket{}, false}
    end
  end

  defp get_window_bits(params, param_name, default) do
    case List.keyfind(params, param_name, 0) do
      {^param_name, value} ->
        case Integer.parse(value) do
          {bits, _} -> max(8, min(bits, 15))
          :error -> default
        end

      nil ->
        default
    end
  end

  defp get_deflate_takeover(params, param_name) do
    # "no_context_takeover" means DON'T keep context → takeover = false
    # Absence means keep context → takeover = true
    case List.keyfind(params, param_name, 0) do
      {^param_name, _} -> false
      nil -> true
    end
  end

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

  defp send_upgrade_request(conn, uri, headers, client_wants_compression?) do
    path = uri.path || "/"
    query = if uri.query, do: "?#{uri.query}", else: ""
    full_path = "#{path}#{query}"

    # Prepare headers for upgrade request
    upgrade_headers = prepare_upgrade_headers(headers, uri.host)

    # Determine the WebSocket scheme based on the URI scheme
    ws_scheme = if uri.scheme == "wss", do: :wss, else: :ws

    # Propose permessage-deflate to upstream if client requested it
    extensions_opt =
      if client_wants_compression?,
        do: [extensions: [Mint.WebSocket.PerMessageDeflate]],
        else: []

    # Use Mint.WebSocket.upgrade to send the upgrade request
    case WebSocket.upgrade(ws_scheme, conn, full_path, upgrade_headers, extensions_opt) do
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
    # Encode with upstream_websocket (proxy is client — masked + compressed)
    case WebSocket.encode(session.upstream_websocket, frame) do
      {:ok, upstream_websocket, data} ->
        upstream_socket = Mint.HTTP.get_socket(session.upstream_conn)

        case send_to_socket(upstream_socket, data) do
          :ok ->
            %{session | upstream_websocket: upstream_websocket}

          {:error, reason} ->
            Logger.error("Failed to forward to upstream: #{inspect(reason)}")
            %{session | upstream_websocket: upstream_websocket}
        end

      {:error, upstream_websocket, reason} ->
        Logger.error("Failed to encode frame for upstream: #{inspect(reason)}")
        %{session | upstream_websocket: upstream_websocket}
    end
  end

  defp forward_to_client(session, frame) do
    # Encode with client_websocket in server-mode (unmasked + compressed)
    case server_encode(session.client_websocket, frame) do
      {:ok, client_websocket, data} ->
        send_to_socket(session.client_socket, data)
        %{session | client_websocket: client_websocket}

      {:error, client_websocket, reason} ->
        Logger.error("Failed to encode frame for client: #{inspect(reason)}")
        %{session | client_websocket: client_websocket}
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
  @ws_passthrough_headers ["sec-websocket-protocol", "sec-websocket-extensions"]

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

  defp cleanup_zlib_streams(session) do
    for ws_key <- [:upstream_websocket, :client_websocket],
        ws = Map.get(session, ws_key),
        ws != nil,
        %{state: %Mint.WebSocket.PerMessageDeflate{inflate: inf, deflate: def}} <-
          ws.extensions do
      try do
        :zlib.close(inf)
        :zlib.close(def)
      catch
        _, _ -> :ok
      end
    end
  end

  defp client_wants_compression?(headers) do
    case get_header_value(headers, "sec-websocket-extensions") do
      nil -> false
      value -> String.downcase(value) =~ "permessage-deflate"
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

  # Strip the mask from a masked WebSocket frame binary to produce a server-mode
  # (unmasked) frame. Handles all three length encodings (7-bit, 16-bit, 64-bit).
  # This is used by server_encode/2 since Mint.WebSocket.encode/2 always produces
  # masked frames (client perspective), but server→client frames must be unmasked.
  defp unmask_frame(<<first_byte, 1::1, len::7, mask::binary-4, payload::binary>>)
       when len <= 125 do
    <<first_byte, 0::1, len::7, xor_mask(payload, mask)::binary>>
  end

  defp unmask_frame(<<first_byte, 1::1, 126::7, ext_len::16, mask::binary-4, payload::binary>>) do
    <<first_byte, 0::1, 126::7, ext_len::16, xor_mask(payload, mask)::binary>>
  end

  defp unmask_frame(<<first_byte, 1::1, 127::7, ext_len::64, mask::binary-4, payload::binary>>) do
    <<first_byte, 0::1, 127::7, ext_len::64, xor_mask(payload, mask)::binary>>
  end

  # Already unmasked — return as-is
  defp unmask_frame(<<_first_byte, 0::1, _rest::bitstring>> = frame), do: frame

  # XOR payload with repeating 4-byte mask key (RFC 6455 Section 5.3)
  # Unmask a WebSocket payload by XOR-ing with the 4-byte mask.
  # Uses an iolist accumulator (prepend + reverse) to avoid the O(n²) binary
  # copy that <<acc::binary, ...>> causes on each iteration.
  defp xor_mask(payload, mask, acc \\ [])
  defp xor_mask(<<>>, _mask, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp xor_mask(<<p::32, rest::binary>>, <<m::32>> = mask, acc) do
    xor_mask(rest, mask, [<<Bitwise.bxor(p, m)::32>> | acc])
  end

  defp xor_mask(<<p::24, rest::binary>>, <<m::24, _::8>> = mask, acc) do
    xor_mask(rest, mask, [<<Bitwise.bxor(p, m)::24>> | acc])
  end

  defp xor_mask(<<p::16, rest::binary>>, <<m::16, _::16>> = mask, acc) do
    xor_mask(rest, mask, [<<Bitwise.bxor(p, m)::16>> | acc])
  end

  defp xor_mask(<<p::8, rest::binary>>, <<m::8, _::24>> = mask, acc) do
    xor_mask(rest, mask, [<<Bitwise.bxor(p, m)::8>> | acc])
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
