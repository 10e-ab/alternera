defmodule ReactiveProxy.Proxy.Http2Handler do
  @moduledoc """
  Handles HTTP/2 cleartext (h2c) connections with prior knowledge.
  Implements HTTP/2 frame processing, stream management, and CONNECT method support.
  """

  require Logger
  import Bitwise
  alias ReactiveProxy.Proxy.HttpExchangeRecorder

  # HTTP/2 Frame Types (RFC 7540)
  @frame_type_data 0x00
  @frame_type_headers 0x01
  @frame_type_priority 0x02
  @frame_type_rst_stream 0x03
  @frame_type_settings 0x04
  @frame_type_push_promise 0x05
  @frame_type_ping 0x06
  @frame_type_goaway 0x07
  @frame_type_window_update 0x08
  @frame_type_continuation 0x09

  # Settings parameters
  @settings_header_table_size 0x01
  @settings_enable_push 0x02
  @settings_max_concurrent_streams 0x03
  @settings_initial_window_size 0x04
  @settings_max_frame_size 0x05
  @settings_max_header_list_size 0x06

  # Error codes
  @no_error 0x00
  @protocol_error 0x01
  @internal_error 0x02
  @flow_control_error 0x03
  @settings_timeout 0x04
  @stream_closed 0x05
  @frame_size_error 0x06
  @refused_stream 0x07
  @cancel 0x08
  @compression_error 0x09
  @connect_error 0x0A
  @enhance_your_calm 0x0B
  @inadequate_security 0x0C
  @http_1_1_required 0x0D

  defmodule State do
    @moduledoc false
    defstruct [
      :socket,
      :connection_id,
      :client_ip,
      :user_id,
      :auth_info,
      streams: %{},
      # Server initiated streams use even numbers
      next_stream_id: 2,
      settings: %{
        header_table_size: 4096,
        # Disabled for proxies
        enable_push: false,
        max_concurrent_streams: 100,
        initial_window_size: 65535,
        max_frame_size: 16384,
        max_header_list_size: 8192
      },
      peer_settings: %{},
      buffer: <<>>,
      goaway_sent: false,
      # HPACK compression/decompression tables (RFC 7541)
      send_hpack_state: nil,
      recv_hpack_state: nil
    ]
  end

  defmodule Stream do
    @moduledoc false
    defstruct [
      :id,
      # :idle, :open, :half_closed_local, :half_closed_remote, :closed
      :state,
      :method,
      :path,
      :authority,
      :scheme,
      headers: [],
      request_body: <<>>,
      response_headers: [],
      response_body: <<>>,
      window_size: 65535
    ]
  end

  @doc """
  Handles an HTTP/2 connection after the preface has been validated.

  remaining_data: Any data after the preface that was already read
  """
  def handle_connection(socket, remaining_data, connection_id, client_ip, user_id, auth_info) do
    Logger.info("[HTTP/2] Starting HTTP/2 handler for connection #{connection_id}")

    # Initialize HPACK compression/decompression tables (4096 bytes as per RFC 7540)
    initial_table_size = 4096

    state = %State{
      socket: socket,
      connection_id: connection_id,
      client_ip: client_ip,
      user_id: user_id,
      auth_info: auth_info,
      buffer: remaining_data,
      send_hpack_state: HPAX.new(initial_table_size),
      recv_hpack_state: HPAX.new(initial_table_size)
    }

    # Send our SETTINGS frame
    send_settings(state)

    # Start processing frames
    process_frames(state)
  end

  defp send_settings(state) do
    settings_payload =
      [
        # Disable server push (we're a proxy)
        <<@settings_enable_push::16, 0::32>>,
        # Max concurrent streams
        <<@settings_max_concurrent_streams::16, state.settings.max_concurrent_streams::32>>,
        # Initial window size
        <<@settings_initial_window_size::16, state.settings.initial_window_size::32>>,
        # Max frame size
        <<@settings_max_frame_size::16, state.settings.max_frame_size::32>>
      ]
      |> IO.iodata_to_binary()

    frame = build_frame(@frame_type_settings, 0x00, 0, settings_payload)
    :gen_tcp.send(state.socket, frame)

    Logger.debug("[HTTP/2] Sent initial SETTINGS frame")
  end

  defp process_frames(state) do
    case read_frame(state) do
      {:ok, frame, new_state} ->
        case handle_frame(frame, new_state) do
          {:continue, updated_state} ->
            process_frames(updated_state)

          {:stop, reason} ->
            Logger.info("[HTTP/2] Connection closed: #{inspect(reason)}")
            :gen_tcp.close(state.socket)

          {:error, error_code, debug_data} ->
            send_goaway(state, error_code, debug_data)
            :gen_tcp.close(state.socket)
        end

      {:need_more_data, new_state} ->
        # Read more data from socket
        case :gen_tcp.recv(state.socket, 0, 30_000) do
          {:ok, data} ->
            process_frames(%{new_state | buffer: new_state.buffer <> data})

          {:error, :closed} ->
            Logger.debug("[HTTP/2] Connection closed by client")

          {:error, reason} ->
            Logger.error("[HTTP/2] Read error: #{inspect(reason)}")
        end

      {:error, reason} ->
        Logger.error("[HTTP/2] Frame reading error: #{inspect(reason)}")
        send_goaway(state, @protocol_error, "Frame reading error")
        :gen_tcp.close(state.socket)
    end
  end

  defp read_frame(%{buffer: buffer} = state) when byte_size(buffer) < 9 do
    # Need at least 9 bytes for frame header
    {:need_more_data, state}
  end

  defp read_frame(%{buffer: buffer} = state) do
    <<length::24, type::8, flags::8, stream_id::32, rest::binary>> = buffer

    if byte_size(rest) >= length do
      # We have the complete frame
      payload = binary_part(rest, 0, length)
      remaining_buffer = binary_part(rest, length, byte_size(rest) - length)

      frame = %{
        length: length,
        type: type,
        flags: flags,
        # Clear reserved bit
        stream_id: stream_id &&& 0x7FFFFFFF,
        payload: payload
      }

      {:ok, frame, %{state | buffer: remaining_buffer}}
    else
      # Need more data for the payload
      {:need_more_data, state}
    end
  end

  defp handle_frame(%{type: @frame_type_settings} = frame, state) do
    handle_settings_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_headers} = frame, state) do
    handle_headers_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_data} = frame, state) do
    handle_data_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_ping} = frame, state) do
    handle_ping_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_window_update} = frame, state) do
    handle_window_update_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_rst_stream} = frame, state) do
    handle_rst_stream_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_goaway} = frame, state) do
    handle_goaway_frame(frame, state)
  end

  defp handle_frame(%{type: type}, state) do
    Logger.warning("[HTTP/2] Ignoring frame type #{type}")
    {:continue, state}
  end

  defp handle_settings_frame(%{flags: flags, stream_id: 0, payload: payload}, state) do
    if (flags &&& 0x01) == 0x01 do
      # ACK flag set, this is acknowledgment of our settings
      Logger.debug("[HTTP/2] Received SETTINGS ACK")
      {:continue, state}
    else
      # Parse settings
      settings = parse_settings(payload)
      Logger.debug("[HTTP/2] Received SETTINGS: #{inspect(settings)}")

      # Send ACK
      ack_frame = build_frame(@frame_type_settings, 0x01, 0, <<>>)
      :gen_tcp.send(state.socket, ack_frame)

      # Update HPACK table size if header_table_size setting changed
      new_state =
        case Map.get(settings, :header_table_size) do
          nil ->
            %{state | peer_settings: Map.merge(state.peer_settings, settings)}

          new_table_size ->
            Logger.debug(
              "[HTTP/2] Resizing HPACK send table from #{state.settings.header_table_size} to #{new_table_size}"
            )

            send_hpack_state = HPAX.resize(state.send_hpack_state, new_table_size)

            %{
              state
              | peer_settings: Map.merge(state.peer_settings, settings),
                send_hpack_state: send_hpack_state
            }
        end

      {:continue, new_state}
    end
  end

  defp handle_settings_frame(%{stream_id: stream_id}, _state) when stream_id != 0 do
    # SETTINGS must be on stream 0
    {:error, @protocol_error, "SETTINGS frame on non-zero stream"}
  end

  defp handle_headers_frame(
         %{stream_id: stream_id, payload: fragment, flags: flags} = _frame,
         state
       ) do
    Logger.info("[HTTP/2] Received HEADERS frame on stream #{stream_id}")

    # Decode HPACK-compressed headers
    case HPAX.decode(fragment, state.recv_hpack_state) do
      {:ok, headers, new_recv_hpack_state} ->
        Logger.debug("[HTTP/2] Decoded headers: #{inspect(headers)}")

        # Parse pseudo-headers and regular headers
        {pseudo_headers, regular_headers} = parse_http2_headers(headers)

        # Extract pseudo-headers
        method = Map.get(pseudo_headers, ":method")
        path = Map.get(pseudo_headers, ":path")
        authority = Map.get(pseudo_headers, ":authority")
        scheme = Map.get(pseudo_headers, ":scheme")

        # Check if END_STREAM flag is set (0x01)
        end_stream = (flags &&& 0x01) == 0x01

        # Create or update stream
        stream = %Stream{
          id: stream_id,
          state: if(end_stream, do: :half_closed_remote, else: :open),
          method: method,
          path: path,
          authority: authority,
          scheme: scheme,
          headers: regular_headers
        }

        new_state = %{
          state
          | streams: Map.put(state.streams, stream_id, stream),
            recv_hpack_state: new_recv_hpack_state
        }

        Logger.info(
          "[HTTP/2] Stream #{stream_id}: #{method} #{scheme}://#{authority}#{path} (end_stream: #{end_stream})"
        )

        # If we have a complete request (END_STREAM), process it
        final_state =
          if end_stream do
            # TODO: Process HTTP/2 request and send response
            updated_hpack_state = send_simple_error_response(new_state, stream_id, 501, "Request processing not yet implemented")
            %{new_state | send_hpack_state: updated_hpack_state}
          else
            new_state
          end

        {:continue, final_state}

      {:error, reason} ->
        Logger.error("[HTTP/2] HPACK decode error: #{inspect(reason)}")
        {:error, @compression_error, "HPACK decompression failed"}
    end
  end

  # Parse HTTP/2 headers into pseudo-headers and regular headers
  defp parse_http2_headers(headers) do
    Enum.reduce(headers, {%{}, []}, fn {name, value}, {pseudo, regular} ->
      if String.starts_with?(name, ":") do
        {Map.put(pseudo, name, value), regular}
      else
        {pseudo, [{name, value} | regular]}
      end
    end)
  end

  defp handle_ping_frame(%{flags: flags, payload: payload}, state) do
    if (flags &&& 0x01) == 0x01 do
      # ACK flag set, this is a response to our ping
      Logger.debug("[HTTP/2] Received PING ACK")
      {:continue, state}
    else
      # Send PING response with ACK flag
      pong_frame = build_frame(@frame_type_ping, 0x01, 0, payload)
      :gen_tcp.send(state.socket, pong_frame)
      {:continue, state}
    end
  end

  defp handle_data_frame(frame, state) do
    Logger.debug("[HTTP/2] Received DATA frame on stream #{frame.stream_id}")
    {:continue, state}
  end

  defp handle_window_update_frame(_frame, state) do
    Logger.debug("[HTTP/2] Received WINDOW_UPDATE frame")
    {:continue, state}
  end

  defp handle_rst_stream_frame(%{stream_id: stream_id}, state) do
    Logger.debug("[HTTP/2] Stream #{stream_id} reset by client")
    {:continue, %{state | streams: Map.delete(state.streams, stream_id)}}
  end

  defp handle_goaway_frame(_frame, _state) do
    Logger.info("[HTTP/2] Received GOAWAY frame")
    {:stop, :goaway_received}
  end

  defp parse_settings(<<>>), do: %{}

  defp parse_settings(<<id::16, value::32, rest::binary>>) do
    setting =
      case id do
        @settings_header_table_size -> {:header_table_size, value}
        @settings_enable_push -> {:enable_push, value == 1}
        @settings_max_concurrent_streams -> {:max_concurrent_streams, value}
        @settings_initial_window_size -> {:initial_window_size, value}
        @settings_max_frame_size -> {:max_frame_size, value}
        @settings_max_header_list_size -> {:max_header_list_size, value}
        _ -> {:"unknown_#{id}", value}
      end

    {key, val} = setting
    Map.put(parse_settings(rest), key, val)
  end

  defp build_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, stream_id::32, payload::binary>>
  end

  defp send_goaway(state, error_code, debug_data) when is_binary(debug_data) do
    # We haven't processed any streams successfully yet
    last_stream_id = 0
    payload = <<last_stream_id::32, error_code::32, debug_data::binary>>
    frame = build_frame(@frame_type_goaway, 0x00, 0, payload)
    :gen_tcp.send(state.socket, frame)
    Logger.info("[HTTP/2] Sent GOAWAY with error #{error_code}: #{debug_data}")
  end

  defp send_simple_error_response(state, stream_id, status_code, message) do
    # Encode response headers using HPACK
    response_headers = [
      {:store, ":status", to_string(status_code)},
      {:store, "content-type", "text/plain"},
      {:store, "content-length", to_string(byte_size(message))}
    ]

    # HPAX.encode returns {encoded_headers, new_state} tuple
    {encoded_headers, new_send_hpack_state} = HPAX.encode(response_headers, state.send_hpack_state)

    # Send HEADERS frame with END_HEADERS flag only (0x04)
    # Do NOT set END_STREAM here since we're sending a DATA frame after
    headers_frame = build_frame(@frame_type_headers, 0x04, stream_id, IO.iodata_to_binary(encoded_headers))
    :gen_tcp.send(state.socket, headers_frame)

    # Send DATA frame with the message body and END_STREAM flag
    data_frame = build_frame(@frame_type_data, 0x01, stream_id, message)
    :gen_tcp.send(state.socket, data_frame)

    Logger.debug("[HTTP/2] Sent HPACK-encoded response #{status_code} on stream #{stream_id}")

    # Return updated HPACK state
    new_send_hpack_state
  end
end
