defmodule ReactiveProxy.Proxy.Http2Handler do
  @moduledoc """
  Handles HTTP/2 cleartext (h2c) connections with prior knowledge.
  Implements HTTP/2 frame processing, stream management, and CONNECT method support.

  Uses GenServer to properly handle both synchronous frame processing and
  asynchronous Task messages, preventing message loss under load.
  """

  use GenServer
  require Logger
  import Bitwise
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.HttpClientAdapter
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.HttpProxyServer
  alias ReactiveProxy.Proxy.RoutingRuleEngine

  # HTTP/2 Frame Types (RFC 7540)
  # Currently used frame types:
  @frame_type_data 0x00
  @frame_type_headers 0x01
  @frame_type_rst_stream 0x03
  @frame_type_settings 0x04
  @frame_type_ping 0x06
  @frame_type_goaway 0x07
  @frame_type_window_update 0x08

  # Additional frame types - defined for future use
  # @frame_type_priority 0x02
  # @frame_type_push_promise 0x05
  # @frame_type_continuation 0x09

  # Settings parameters
  @settings_header_table_size 0x01
  @settings_enable_push 0x02
  @settings_max_concurrent_streams 0x03
  @settings_initial_window_size 0x04
  @settings_max_frame_size 0x05
  @settings_max_header_list_size 0x06

  # Error codes (RFC 7540 Section 7)
  # Currently used error codes:
  @protocol_error 0x01
  @compression_error 0x09

  # Additional HTTP/2 error codes - defined for future use
  # @no_error 0x00
  # @internal_error 0x02
  # @flow_control_error 0x03
  # @settings_timeout 0x04
  # @stream_closed 0x05
  # @frame_size_error 0x06
  # @refused_stream 0x07
  # @cancel 0x08
  # @connect_error 0x0A
  # @enhance_your_calm 0x0B
  # @inadequate_security 0x0C
  # @http_1_1_required 0x0D

  defmodule State do
    @moduledoc false
    defstruct [
      :socket,
      :socket_type,
      # :gen_tcp or :ssl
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
        initial_window_size: 65_535,
        max_frame_size: 16_384,
        max_header_list_size: 8192
      },
      peer_settings: %{},
      buffer: <<>>,
      goaway_sent: false,
      # HPACK compression/decompression tables (RFC 7541)
      send_hpack_state: nil,
      recv_hpack_state: nil,
      # Track streaming responses (stream_id => %{status: ..., headers: ..., bytes_sent: ...})
      streaming_responses: %{}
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
      # Changed to IOList for O(1) appends instead of O(n²) binary concatenation
      request_body: [],
      # StreamingBodyCollector for efficient request body capture
      request_collector: nil,
      # StreamingBodyCollector for efficient response body capture
      response_collector: nil,
      # HttpExchangeRecorder prepared request for recording
      prepared_request: nil,
      # Timestamp when upstream request started
      request_start_time: nil,
      response_headers: [],
      response_body: <<>>,
      window_size: 65_535
    ]
  end

  @doc """
  Handles an HTTP/2 connection after the preface has been validated.

  Starts a GenServer process to handle the connection asynchronously.

  remaining_data: Any data after the preface that was already read
  socket_type: :gen_tcp (default) or :ssl
  """
  def handle_connection(
        socket,
        remaining_data,
        connection_id,
        client_ip,
        user_id,
        auth_info,
        socket_type \\ :gen_tcp,
        settings_sent \\ false
      ) do
    Logger.info(
      "[HTTP/2] Starting HTTP/2 handler for connection #{connection_id} (socket_type: #{socket_type}, settings_sent: #{settings_sent})"
    )

    # Initialize HPACK compression/decompression tables (4096 bytes as per RFC 7540)
    initial_table_size = 4096

    initial_state = %{
      socket: socket,
      socket_type: socket_type,
      connection_id: connection_id,
      client_ip: client_ip,
      user_id: user_id,
      auth_info: auth_info,
      buffer: remaining_data,
      send_hpack_state: HPAX.new(initial_table_size),
      recv_hpack_state: HPAX.new(initial_table_size),
      settings_sent: settings_sent
    }

    # Start GenServer for this connection
    {:ok, pid} = GenServer.start_link(__MODULE__, initial_state)

    # Transfer socket control to the GenServer process
    case socket_type do
      :ssl ->
        :ssl.controlling_process(socket, pid)

      :gen_tcp ->
        :gen_tcp.controlling_process(socket, pid)
    end

    # Now that the GenServer owns the socket, tell it to start processing
    GenServer.cast(pid, :start_processing)

    # Keep the calling process alive while the GenServer handles the connection
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} ->
        case reason do
          :normal ->
            Logger.info("[HTTP/2] Connection #{connection_id} closed normally")

          other ->
            Logger.error(
              "[HTTP/2] Connection #{connection_id} closed with reason: #{inspect(other)}"
            )
        end
    end
  end

  ## GenServer Callbacks

  @impl GenServer
  def init(initial_state) do
    # Convert initial state map to State struct
    state = struct(State, initial_state)

    # DON'T set socket to active mode yet - we don't own the socket until
    # controlling_process is called. We'll do it in handle_cast(:start_processing)

    # Send SETTINGS frame unless already sent by caller
    unless initial_state.settings_sent do
      send_settings(state)
    end

    # Don't process buffer yet - wait for :start_processing cast
    {:ok, state}
  end

  @impl GenServer
  def handle_cast(:start_processing, state) do
    # Now we own the socket, set it to active mode
    case state.socket_type do
      :ssl ->
        :ssl.setopts(state.socket, active: :once)

      :gen_tcp ->
        :inet.setopts(state.socket, active: :once)
    end

    # Process any data that was already in the buffer (from remaining_data)
    state =
      if byte_size(state.buffer) > 0 do
        Logger.debug("[HTTP/2] Processing #{byte_size(state.buffer)} bytes from initial buffer")
        process_buffered_frames(state)
      else
        state
      end

    # Socket data will continue to arrive via handle_info
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:ssl, socket, data}, %{socket: socket, socket_type: :ssl} = state) do
    # Got data from SSL socket - append to buffer
    new_state = %{state | buffer: state.buffer <> data}

    # Process all complete frames in buffer
    updated_state = process_buffered_frames(new_state)

    # Re-enable active mode for next packet (flow control)
    :ssl.setopts(socket, active: :once)

    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:tcp, socket, data}, %{socket: socket, socket_type: :gen_tcp} = state) do
    # Got data from TCP socket - append to buffer
    new_state = %{state | buffer: state.buffer <> data}

    # Process all complete frames in buffer
    updated_state = process_buffered_frames(new_state)

    # Re-enable active mode for next packet (flow control)
    :inet.setopts(socket, active: :once)

    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:ssl_closed, socket}, %{socket: socket} = state) do
    Logger.info("[HTTP/2] SSL connection closed by client")
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    Logger.info("[HTTP/2] TCP connection closed by client")
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info({:ssl_error, socket, reason}, %{socket: socket} = state) do
    Logger.error("[HTTP/2] SSL error: #{inspect(reason)}")
    {:stop, reason, state}
  end

  @impl GenServer
  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state) do
    Logger.error("[HTTP/2] TCP error: #{inspect(reason)}")
    {:stop, reason, state}
  end

  @impl GenServer
  def handle_info({:stream_response, stream_id, result}, state) do
    # Handle async stream response (legacy non-streaming path)
    updated_state = handle_stream_response(state, stream_id, result)
    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_status, stream_id, status}, state) do
    # Handle streaming status - start response collector and prepare for recording
    Logger.debug("[HTTP/2] Stream #{stream_id} received status: #{status}")

    # Get the stream to access request info for recording
    stream = Map.get(state.streams, stream_id)

    # Get existing stream_data (may already have prepared_request from recording_info message)
    existing_stream_data = Map.get(state.streaming_responses, stream_id, %{})

    # Initialize response collector and recording if we have stream info
    new_data =
      if stream do
        # Generate record ID for this exchange
        record_id = Ecto.UUID.generate()

        # Start response body collector
        response_collector =
          ReactiveProxy.StreamingBodyCollector.start_collection(record_id,
            # Will be updated when headers arrive
            content_type: "application/octet-stream",
            # Will be known from prepared_request
            tenant_id: "unknown",
            request_host: stream.authority
          )

        %{
          status: status,
          response_collector: response_collector,
          record_id: record_id
        }
      else
        %{status: status}
      end

    # IMPORTANT: Merge with existing data to preserve prepared_request if already set
    updated_stream_data = Map.merge(existing_stream_data, new_data)

    updated_state = %{
      state
      | streaming_responses: Map.put(state.streaming_responses, stream_id, updated_stream_data)
    }

    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info(
        {:stream_recording_info, stream_id, prepared_request, request_start_time},
        state
      ) do
    # Store recording info for later use in handle_stream_complete
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    updated_stream_data =
      stream_data
      |> Map.put(:prepared_request, prepared_request)
      |> Map.put(:request_start_time, request_start_time)

    updated_state = %{
      state
      | streaming_responses: Map.put(state.streaming_responses, stream_id, updated_stream_data)
    }

    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_headers, stream_id, headers}, state) do
    # Handle streaming headers - send HEADERS frame to client immediately
    Logger.debug("[HTTP/2] Stream #{stream_id} received #{length(headers)} headers")
    updated_state = handle_stream_headers(state, stream_id, headers)
    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_data, stream_id, chunk}, state) do
    # Handle streaming data - send DATA frame to client immediately
    Logger.debug("[HTTP/2] Stream #{stream_id} received #{byte_size(chunk)} bytes")
    updated_state = handle_stream_data(state, stream_id, chunk)
    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_complete, stream_id, result}, state) do
    # Handle stream completion - send final DATA frame with END_STREAM
    Logger.debug("[HTTP/2] Stream #{stream_id} complete: #{inspect(result)}")
    updated_state = handle_stream_complete(state, stream_id, result)
    {:noreply, updated_state}
  end

  @impl GenServer
  def terminate(reason, state) do
    Logger.debug("[HTTP/2] Connection #{state.connection_id} terminating: #{inspect(reason)}")
    socket_close(state)
    :ok
  end

  ## Private Functions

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
    socket_send(state, frame)

    Logger.debug("[HTTP/2] Sent initial SETTINGS frame")
  end

  # Process all complete frames from buffer
  defp process_buffered_frames(state) do
    case try_parse_frame(state.buffer) do
      {:ok, frame, remaining} ->
        # Got a complete frame - update buffer and handle it
        new_state = %{state | buffer: remaining}

        # Handle the frame
        case handle_frame(frame, new_state) do
          {:continue, updated_state} ->
            # Recursively process more frames if buffer has data
            process_buffered_frames(updated_state)

          {:stop, reason} ->
            # Connection should be closed - terminate GenServer
            # Note: We can't return {:stop, ...} from a helper function
            # Just log and mark for closure
            Logger.info("[HTTP/2] Connection closing: #{inspect(reason)}")
            send_goaway(new_state, 0x00, "")
            new_state

          {:error, error_code, debug_data} ->
            # Protocol error - send GOAWAY
            Logger.error("[HTTP/2] Protocol error: #{inspect(debug_data)}")
            send_goaway(new_state, error_code, debug_data)
            new_state
        end

      :need_more_data ->
        # Not enough data for a complete frame - wait for more
        state
    end
  end

  # Try to parse a frame from the buffer without blocking
  defp try_parse_frame(buffer) when byte_size(buffer) < 9 do
    # Need at least 9 bytes for frame header
    :need_more_data
  end

  defp try_parse_frame(buffer) do
    <<length::24, type::8, flags::8, stream_id::32, rest::binary>> = buffer

    if byte_size(rest) >= length do
      # We have the complete frame
      payload = binary_part(rest, 0, length)
      remaining = binary_part(rest, length, byte_size(rest) - length)

      frame = %{
        length: length,
        type: type,
        flags: flags,
        # Clear reserved bit
        stream_id: stream_id &&& 0x7FFFFFFF,
        payload: payload
      }

      {:ok, frame, remaining}
    else
      # Need more data for the payload
      :need_more_data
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
      socket_send(state, ack_frame)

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
         %{stream_id: stream_id, payload: payload, flags: flags} = _frame,
         state
       ) do
    Logger.info("[HTTP/2] Received HEADERS frame on stream #{stream_id}, flags: #{flags}")

    # Parse HEADERS frame payload to extract the actual header block fragment
    # HEADERS frame format (RFC 7540 Section 6.2):
    # - If PADDED (0x08): first byte is pad length
    # - If PRIORITY (0x20): next 5 bytes are stream dependency + weight
    # - Then the header block fragment
    # - Then padding bytes (if PADDED)

    padded = (flags &&& 0x08) == 0x08
    priority = (flags &&& 0x20) == 0x20

    {fragment, _rest} =
      case {padded, priority, payload} do
        {true, true, <<pad_len::8, _e_and_dep::32, _weight::8, rest::binary>>} ->
          # Both PADDED and PRIORITY flags set
          fragment_len = byte_size(rest) - pad_len
          <<frag::binary-size(fragment_len), padding::binary>> = rest
          {frag, padding}

        {true, false, <<pad_len::8, rest::binary>>} ->
          # Only PADDED flag set
          fragment_len = byte_size(rest) - pad_len
          <<frag::binary-size(fragment_len), padding::binary>> = rest
          {frag, padding}

        {false, true, <<_e_and_dep::32, _weight::8, rest::binary>>} ->
          # Only PRIORITY flag set
          {rest, <<>>}

        {false, false, data} ->
          # No flags, entire payload is the header block fragment
          {data, <<>>}
      end

    Logger.debug(
      "[HTTP/2] Extracted header fragment: #{byte_size(fragment)} bytes (from #{byte_size(payload)} total)"
    )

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

        # Extract content-type from headers for collector
        content_type =
          regular_headers
          |> Enum.find(fn {key, _value} -> String.downcase(key) == "content-type" end)
          |> case do
            {_key, value} -> value
            nil -> "application/octet-stream"
          end

        # Start StreamingBodyCollector for request body capture
        # Note: We don't have tenant_id yet (requires authentication), so we'll use "unknown" for now
        # The collector will still work, but domain filtering won't be applied until we know the tenant
        record_id = Ecto.UUID.generate()

        request_collector =
          if end_stream do
            nil
          else
            # Only start collector if more DATA frames are expected
            collector_opts = [
              content_type: content_type,
              tenant_id: "unknown",
              # Will be updated after authentication
              request_host: authority
            ]

            ReactiveProxy.StreamingBodyCollector.start_collection(record_id, collector_opts)
          end

        # Create or update stream
        stream = %Stream{
          id: stream_id,
          state: if(end_stream, do: :half_closed_remote, else: :open),
          method: method,
          path: path,
          authority: authority,
          scheme: scheme,
          headers: regular_headers,
          request_collector: request_collector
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
            # Process HTTP/2 request asynchronously through existing proxy logic
            process_http2_request_async(new_state, stream)
          else
            # More DATA frames expected, keep the stream open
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
        # Keep as list of tuples for compatibility with rest of proxy code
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
      socket_send(state, pong_frame)
      {:continue, state}
    end
  end

  defp handle_data_frame(%{stream_id: stream_id, payload: data, flags: flags} = _frame, state) do
    Logger.debug("[HTTP/2] Received DATA frame on stream #{stream_id}, size: #{byte_size(data)}")

    case Map.get(state.streams, stream_id) do
      nil ->
        Logger.warning("[HTTP/2] Received DATA for unknown stream #{stream_id}")
        {:continue, state}

      stream ->
        # Append data to stream's request body using IOList (O(1) instead of O(n²))
        updated_stream = %{stream | request_body: [stream.request_body, data]}

        # Add chunk to request collector if present
        updated_stream =
          if stream.request_collector do
            case ReactiveProxy.StreamingBodyCollector.add_chunk(stream.request_collector, data) do
              {:ok, updated_collector} ->
                %{updated_stream | request_collector: updated_collector}

              {:stop_collecting, _reason, collector_with_partial} ->
                Logger.debug("[HTTP/2] Request collector stopped for stream #{stream_id}")
                %{updated_stream | request_collector: collector_with_partial}
            end
          else
            updated_stream
          end

        # Check if END_STREAM flag is set (0x01)
        end_stream = (flags &&& 0x01) == 0x01

        new_state = %{state | streams: Map.put(state.streams, stream_id, updated_stream)}

        # If we have a complete request (END_STREAM), process it
        final_state =
          if end_stream do
            # Update stream state to half_closed_remote
            stream_with_state = %{updated_stream | state: :half_closed_remote}

            state_with_stream = %{
              new_state
              | streams: Map.put(new_state.streams, stream_id, stream_with_state)
            }

            # Process the request asynchronously
            process_http2_request_async(state_with_stream, stream_with_state)
          else
            new_state
          end

        {:continue, final_state}
    end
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

  # Handle async stream responses from spawned tasks
  defp handle_stream_response(state, stream_id, result) do
    case result do
      {:ok, %Req.Response{} = response} ->
        # Success - encode and send HTTP/2 response
        # Return the updated state with new HPACK state
        send_http2_response(state, stream_id, response)

      {:error, {status_code, message}} ->
        # Error - send simple error response
        updated_hpack_state = send_simple_error_response(state, stream_id, status_code, message)
        %{state | send_hpack_state: updated_hpack_state}
    end
  end

  # Handle streaming headers - send HEADERS frame immediately
  defp handle_stream_headers(state, stream_id, headers) do
    # Get status from streaming_responses state
    status = get_in(state.streaming_responses, [stream_id, :status]) || 200

    # Build response headers (including pseudo-headers)
    response_headers = [
      {:store, ":status", to_string(status)}
    ]

    # Filter and add regular headers
    filtered_headers =
      headers
      |> Enum.reject(fn {key, _value} ->
        String.downcase(key) in [
          "transfer-encoding",
          "connection",
          "keep-alive",
          "proxy-authenticate",
          "proxy-authorization",
          "trailer",
          "upgrade",
          "proxy-connection"
        ]
      end)
      |> Enum.map(fn {key, value} -> {:store, String.downcase(key), value} end)

    response_headers = response_headers ++ filtered_headers

    # Encode headers using HPACK
    {encoded_headers, new_send_hpack_state} =
      HPAX.encode(response_headers, state.send_hpack_state)

    # Send HEADERS frame with END_HEADERS flag only (0x04)
    # No END_STREAM yet - data will follow
    headers_frame =
      build_frame(@frame_type_headers, 0x04, stream_id, IO.iodata_to_binary(encoded_headers))

    socket_send(state, headers_frame)

    Logger.debug("[HTTP/2] Sent HEADERS frame for stream #{stream_id} (status: #{status})")

    # Update state with new HPACK state and mark headers sent
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    updated_stream_data =
      stream_data
      |> Map.put(:headers_sent, true)
      |> Map.put(:bytes_sent, 0)

    state
    |> Map.put(:send_hpack_state, new_send_hpack_state)
    |> Map.put(
      :streaming_responses,
      Map.put(state.streaming_responses, stream_id, updated_stream_data)
    )
  end

  # Handle streaming data - send DATA frame immediately and capture body
  defp handle_stream_data(state, stream_id, chunk) do
    # Send DATA frame without END_STREAM flag (more data may follow)
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)

    # If chunk is larger than max_frame_size, need to split it
    if byte_size(chunk) <= max_frame_size do
      # Fits in one frame
      data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
      socket_send(state, data_frame)
    else
      # Need to split into multiple frames
      send_data_chunks_no_end_stream(state, stream_id, chunk, max_frame_size, 0)
    end

    # Add chunk to response collector if present
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    updated_stream_data =
      if Map.has_key?(stream_data, :response_collector) do
        case ReactiveProxy.StreamingBodyCollector.add_chunk(stream_data.response_collector, chunk) do
          {:ok, updated_collector} ->
            Map.put(stream_data, :response_collector, updated_collector)

          {:stop_collecting, _reason, collector_with_partial} ->
            Logger.debug("[HTTP/2] Response collector stopped for stream #{stream_id}")
            Map.put(stream_data, :response_collector, collector_with_partial)
        end
      else
        stream_data
      end

    # Update bytes sent counter
    current_bytes = Map.get(updated_stream_data, :bytes_sent, 0)

    updated_stream_data =
      Map.put(updated_stream_data, :bytes_sent, current_bytes + byte_size(chunk))

    %{
      state
      | streaming_responses: Map.put(state.streaming_responses, stream_id, updated_stream_data)
    }
  end

  # Send DATA chunks without END_STREAM flag
  defp send_data_chunks_no_end_stream(state, stream_id, data, max_frame_size, offset)
       when offset + max_frame_size >= byte_size(data) do
    # Last chunk, but still no END_STREAM (will be sent in handle_stream_complete)
    remaining = byte_size(data) - offset
    chunk = binary_part(data, offset, remaining)
    data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
    socket_send(state, data_frame)
  end

  defp send_data_chunks_no_end_stream(state, stream_id, data, max_frame_size, offset) do
    # Send one chunk and continue
    chunk = binary_part(data, offset, max_frame_size)
    data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
    socket_send(state, data_frame)

    send_data_chunks_no_end_stream(
      state,
      stream_id,
      data,
      max_frame_size,
      offset + max_frame_size
    )
  end

  # Handle stream completion - send final DATA frame with END_STREAM
  defp handle_stream_complete(state, stream_id, result) do
    # IMPORTANT: Get stream_data and immediately delete it from state to prevent
    # race condition where stream ID gets reused before we finish recording
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    state_with_deleted_stream = %{
      state
      | streaming_responses: Map.delete(state.streaming_responses, stream_id)
    }

    case result do
      {:ok, response} ->
        # Success - send empty DATA frame with END_STREAM flag
        data_frame = build_frame(@frame_type_data, 0x01, stream_id, "")
        socket_send(state_with_deleted_stream, data_frame)

        total_bytes = Map.get(stream_data, :bytes_sent, 0)

        Logger.info(
          "[HTTP/2] Stream #{stream_id} completed successfully, #{total_bytes} bytes sent"
        )

        # Finalize response collector and record exchange if we have recording info
        if Map.has_key?(stream_data, :prepared_request) do
          # Finalize collector
          storage_result =
            if Map.has_key?(stream_data, :response_collector) do
              ReactiveProxy.StreamingBodyCollector.finalize(stream_data.response_collector)
            else
              {:no_collector, nil}
            end

          # Calculate response time
          request_start_time = Map.get(stream_data, :request_start_time)

          response_time =
            if request_start_time do
              System.monotonic_time(:millisecond) - request_start_time
            else
              0
            end

          # Build response with storage result for recording
          # IMPORTANT: Populate response.body with content from collector so HttpExchangeRecorder can save it
          response_with_storage =
            case storage_result do
              {:ok, storage_info} ->
                # Put content in response.body (may be nil for file storage) AND keep storage_info for metadata
                response
                |> Map.put(:body, storage_info.content)
                |> Map.put(:body_storage, storage_result)

              {:no_collector, nil} ->
                # No collector, keep response as is
                response

              _ ->
                # Other cases, keep response as is
                response
            end

          # Record the exchange
          HttpExchangeRecorder.record_exchange_async(
            stream_data.prepared_request,
            response_with_storage,
            response_time,
            # retry_count
            0
          )

          Logger.debug("[HTTP/2] Stream #{stream_id} exchange recorded")
        end

        # Return state with stream already deleted (done at the start of function)
        state_with_deleted_stream

      {:error, {status_code, message}} ->
        # Error - send error response if headers haven't been sent yet
        headers_sent? = Map.get(stream_data, :headers_sent)

        if headers_sent? do
          # Headers already sent, just send RST_STREAM
          Logger.error("[HTTP/2] Stream #{stream_id} failed after headers sent: #{message}")
          send_rst_stream(state_with_deleted_stream, stream_id, 0x02)
          # INTERNAL_ERROR
          # Return state with stream already deleted
          state_with_deleted_stream
        else
          # Headers not sent yet, can send proper error response
          Logger.error("[HTTP/2] Stream #{stream_id} failed before headers sent: #{message}")

          updated_hpack_state =
            send_simple_error_response(state_with_deleted_stream, stream_id, status_code, message)

          # Record the failed exchange if we have recording info
          if Map.has_key?(stream_data, :prepared_request) do
            # Calculate response time
            request_start_time = Map.get(stream_data, :request_start_time)

            response_time =
              if request_start_time do
                System.monotonic_time(:millisecond) - request_start_time
              else
                0
              end

            # Record the failed exchange
            HttpExchangeRecorder.record_failed_exchange_async(
              stream_data.prepared_request,
              message,
              response_time,
              status_code,
              message,
              "text/plain"
            )

            Logger.debug("[HTTP/2] Stream #{stream_id} failed exchange recorded")
          end

          # Return state with updated HPACK and stream already deleted
          %{state_with_deleted_stream | send_hpack_state: updated_hpack_state}
        end
    end
  end

  # Send RST_STREAM frame
  defp send_rst_stream(state, stream_id, error_code) do
    payload = <<error_code::32>>
    frame = build_frame(@frame_type_rst_stream, 0x00, stream_id, payload)
    socket_send(state, frame)
    Logger.debug("[HTTP/2] Sent RST_STREAM for stream #{stream_id}, error: #{error_code}")
  end

  defp send_goaway(state, error_code, debug_data) when is_binary(debug_data) do
    # We haven't processed any streams successfully yet
    last_stream_id = 0
    payload = <<last_stream_id::32, error_code::32, debug_data::binary>>
    frame = build_frame(@frame_type_goaway, 0x00, 0, payload)
    socket_send(state, frame)
    Logger.info("[HTTP/2] Sent GOAWAY with error #{error_code}: #{debug_data}")
  end

  # Spawn an async task to process the HTTP/2 request
  # This allows multiple streams to be processed concurrently
  defp process_http2_request_async(state, stream) do
    # Spawn a task to handle this stream's request
    parent_pid = self()
    client_ip = state.client_ip

    Task.start(fn ->
      # Create streaming callback that sends messages back to handler
      stream_callback = fn
        {:status, status} ->
          send(parent_pid, {:stream_status, stream.id, status})

        {:headers, headers} ->
          send(parent_pid, {:stream_headers, stream.id, headers})

        {:data, chunk} ->
          send(parent_pid, {:stream_data, stream.id, chunk})

        {:recording_info, prepared_request, request_start_time} ->
          # Send recording info back to handler so it can record the exchange
          send(
            parent_pid,
            {:stream_recording_info, stream.id, prepared_request, request_start_time}
          )
      end

      result = process_http2_request_sync(client_ip, stream, stream_callback)

      # Send completion message (either success or error)
      send(parent_pid, {:stream_complete, stream.id, result})
    end)

    # Return state immediately - response will be sent when we receive the message
    state
  end

  # Synchronous version for processing within a task
  # Returns {:ok, response} or {:error, reason}
  # stream_callback is optional - if provided, enables streaming mode
  defp process_http2_request_sync(client_ip, stream, stream_callback) do
    # For HTTP/2 proxy requests, the :path pseudo-header may contain either:
    # 1. A full URL: "http://example.com/path" (common for proxies)
    # 2. Just a path: "/path" (direct HTTP/2 connections)
    url =
      if String.starts_with?(stream.path, "http://") or
           String.starts_with?(stream.path, "https://") do
        # Full URL in :path - use it directly
        stream.path
      else
        # Relative path - construct full URL from pseudo-headers
        "#{stream.scheme}://#{stream.authority}#{stream.path}"
      end

    # Extract just the path component for request_data.uri
    # When making upstream HTTP/2 requests, we need to send only the path in the :path pseudo-header
    uri_path =
      if String.starts_with?(stream.path, "http://") or
           String.starts_with?(stream.path, "https://") do
        # stream.path contains full URL - extract just the path
        case URI.parse(stream.path) do
          %URI{path: path, query: query} when is_binary(path) ->
            if query do
              "#{path}?#{query}"
            else
              path
            end

          _ ->
            "/"
        end
      else
        # stream.path already contains just the path
        stream.path
      end

    # Convert HTTP/2 request to standard request_data format
    # Note: Convert headers list to map for database storage
    # IMPORTANT: Add Host header from :authority pseudo-header for HTTP/1.1 upstream compatibility
    # IMPORTANT: In HTTP/2, multiple cookie headers must be merged with "; " separator
    headers_with_host =
      stream.headers
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        case String.downcase(key) do
          "cookie" ->
            # Merge cookie values with semicolon separator per HTTP/1.1 spec
            Map.update(acc, key, value, fn existing -> "#{existing}; #{value}" end)

          _ ->
            Map.put(acc, key, value)
        end
      end)
      |> Map.put("Host", stream.authority)

    # Convert IOList to binary for request body
    request_body_binary = IO.iodata_to_binary(stream.request_body)

    request_data = %{
      method: stream.method,
      uri: uri_path,
      headers: headers_with_host,
      body: request_body_binary,
      client_ip: client_ip,
      client_protocol: "HTTP/2"
    }

    Logger.debug("[HTTP/2] Processing request: #{inspect(request_data, pretty: true)}")

    # Authenticate request (pass client IP for IP-based auth)
    case Authenticator.authenticate(request_data.headers, client_ip) do
      {:ok, user_id, auth_info} ->
        auth_method = Map.get(auth_info, :method, "unknown")
        auth_ip = Map.get(auth_info, :ip) || client_ip

        Logger.info(
          "[HTTP/2] Stream #{stream.id} ✓ Authenticated - Method: #{auth_method}, IP: #{auth_ip}"
        )

        # Get tenant_id from auth_info
        tenant_id = Map.get(auth_info, :tenant_id)

        # Check tenant's client protocol preference
        settings = ReactiveProxy.SettingsCache.get_settings(tenant_id)
        client_protocol_preference = Map.get(settings, :client_protocol_preference, :http1_only)

        # Enforce tenant's client protocol preference
        case client_protocol_preference do
          :http1_only ->
            # HTTP/2 is not allowed for this tenant
            Logger.warning(
              "[HTTP/2] Stream #{stream.id} rejecting HTTP/2 request - tenant #{tenant_id} has client_protocol_preference: http1_only"
            )

            # Record this policy enforcement rejection
            prepared_request =
              HttpExchangeRecorder.broadcast_request(
                request_data,
                url,
                user_id,
                auth_info
              )

            error_reason =
              "HTTP/2 not allowed - tenant has client_protocol_preference: http1_only"

            HttpExchangeRecorder.record_failed_exchange_async(
              prepared_request,
              error_reason,
              0,
              421,
              "Misdirected Request - HTTP/2 not allowed for this tenant",
              "text/plain"
            )

            {:error, {421, "Misdirected Request - HTTP/2 not allowed for this tenant"}}

          :auto ->
            # HTTP/2 is allowed, continue processing
            Logger.debug(
              "[HTTP/2] Stream #{stream.id} tenant allows HTTP/2 (client_protocol_preference: auto)"
            )

            # Apply routing rules if tenant_id is available
            request_data_with_rules =
              if tenant_id do
                case RoutingRuleEngine.apply_rules(
                       Map.put(request_data, :host, stream.authority),
                       tenant_id
                     ) do
                  {:ok, transformed, matching_rules} ->
                    # Extract configuration overrides from first matching rule
                    rule_overrides = extract_rule_overrides(matching_rules)

                    # Update request_data with transformations
                    request_data
                    |> Map.merge(transformed)
                    |> Map.put(:routing_rules_applied, matching_rules != [])
                    |> Map.put(:matching_rules, matching_rules)
                    |> Map.merge(rule_overrides)

                  {:error, reason} ->
                    Logger.error(
                      "[HTTP/2] Failed to apply routing rules for stream #{stream.id}: #{inspect(reason)}"
                    )

                    request_data
                end
              else
                request_data
              end

            # Update URL if routing rules transformed it
            final_url =
              case request_data_with_rules[:transformed_url] do
                nil -> url
                transformed_url -> transformed_url
              end

            # Determine if exchange should be recorded based on:
            # 1. Recording mode and host ignore/record lists
            # 2. Routing rules compiler options (record_exchanges flag)
            # 3. Rate limiting settings
            is_host_ignored =
              HttpProxyServer.should_ignore_host?(stream.authority, tenant_id)

            should_record =
              not is_host_ignored &&
                HttpProxyServer.should_record_exchange(
                  request_data_with_rules,
                  tenant_id
                ) &&
                HttpProxyServer.should_record_based_on_rate_limit(tenant_id)

            # Broadcast request and prepare for recording only if recording is enabled
            prepared_request =
              if should_record do
                HttpExchangeRecorder.broadcast_request(
                  request_data_with_rules,
                  final_url,
                  user_id,
                  auth_info
                )
              else
                # Return a minimal structure for non-recorded requests
                %{request_data: request_data_with_rules, url: final_url, user_id: user_id}
              end

            # Start timing the upstream request
            request_start_time = System.monotonic_time(:millisecond)

            # If streaming, send recording info back to handler via callback
            if stream_callback do
              stream_callback.({:recording_info, prepared_request, request_start_time})
            end

            # Make upstream request using existing proxy logic (with potentially transformed URL)
            case make_upstream_request(
                   request_data_with_rules,
                   final_url,
                   tenant_id,
                   stream_callback
                 ) do
              {:ok, response} ->
                response_time = System.monotonic_time(:millisecond) - request_start_time

                Logger.info(
                  "[HTTP/2] Stream #{stream.id} got response: #{response.status} from #{url} (#{response_time}ms)"
                )

                # Record the successful exchange ONLY if recording is enabled AND NOT streaming
                # (streaming path records in handle_stream_complete with captured body)
                if should_record && stream_callback == nil do
                  HttpExchangeRecorder.record_exchange_async(
                    prepared_request,
                    response,
                    response_time,
                    # retry_count
                    0
                  )
                end

                {:ok, response}

              {:error, reason} ->
                response_time = System.monotonic_time(:millisecond) - request_start_time

                Logger.error(
                  "[HTTP/2] Stream #{stream.id} upstream request failed: #{inspect(reason)} (#{response_time}ms)"
                )

                # Record the failed exchange ONLY if recording is enabled AND NOT streaming
                # (streaming path records in handle_stream_complete)
                if should_record && stream_callback == nil do
                  HttpExchangeRecorder.record_failed_exchange_async(
                    prepared_request,
                    reason,
                    response_time,
                    # status_code
                    502,
                    "Bad Gateway: #{inspect(reason)}",
                    "text/plain"
                  )
                end

                {:error, {502, "Bad Gateway: #{inspect(reason)}"}}
            end
        end

      {:error, reason} ->
        Logger.warning(
          "[HTTP/2] Stream #{stream.id} authentication failed for IP #{client_ip}: #{inspect(reason)}"
        )

        {:error, {407, "Proxy Authentication Required"}}
    end
  end

  # Unused function - kept for potential future use
  # defp convert_headers_to_map(headers) do
  #   headers
  #   |> Enum.into(%{})
  # end

  defp make_upstream_request(request_data, url, tenant_id, response_callback) do
    headers = Map.to_list(request_data.headers)

    # Remove hop-by-hop headers and accept-encoding to prevent compressed responses
    headers =
      Enum.reject(headers, fn {key, _value} ->
        String.downcase(key) in [
          "connection",
          "proxy-connection",
          "upgrade",
          "te",
          "transfer-encoding",
          "content-length",
          "accept-encoding"
        ]
      end)

    # Add Content-Length header if we have a body
    headers =
      if request_data.body && request_data.body != "" do
        body_size = byte_size(request_data.body)
        [{"content-length", Integer.to_string(body_size)} | headers]
      else
        headers
      end

    method = String.downcase(request_data.method)

    # Build options - add response_callback if provided for streaming
    opts = [
      tenant_id: tenant_id || "default",
      timeout: 60_000,
      follow_redirects: false,
      decode_body: false
    ]

    opts =
      if response_callback do
        Keyword.put(opts, :response_callback, response_callback)
      else
        opts
      end

    # Use HttpClientAdapter to make the request
    # decode_body: false - keep original compressed response for client forwarding
    # We'll decompress separately for database storage and broadcasting
    case HttpClientAdapter.request(
           String.to_atom(method),
           url,
           headers,
           request_data.body,
           opts
         ) do
      {:ok, %Req.Response{} = response} ->
        {:ok, response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_http2_response(state, stream_id, %Req.Response{} = response) do
    # Prepare response body
    body_binary =
      if response.body do
        case response.body do
          binary when is_binary(binary) -> binary
          other -> Jason.encode!(other)
        end
      else
        ""
      end

    # Build response headers (including pseudo-headers)
    response_headers = [
      {:store, ":status", to_string(response.status)}
    ]

    # Filter and add regular headers
    # Note: We keep content-encoding since we're forwarding the original compressed response
    filtered_headers =
      response.headers
      |> Enum.reject(fn {key, _values} ->
        String.downcase(key) in [
          "transfer-encoding",
          "connection",
          "keep-alive",
          "proxy-authenticate",
          "proxy-authorization",
          "trailer",
          "upgrade",
          "proxy-connection"
        ]
      end)
      |> Enum.flat_map(fn
        {key, values} when is_list(values) ->
          Enum.map(values, fn value -> {:store, String.downcase(key), value} end)

        {key, value} when is_binary(value) ->
          [{:store, String.downcase(key), value}]
      end)

    # In HTTP/2, content-length is optional and length is determined by DATA frames
    # Don't add it as it can cause issues with some clients
    response_headers = response_headers ++ filtered_headers

    # Encode headers using HPACK
    {encoded_headers, new_send_hpack_state} =
      HPAX.encode(response_headers, state.send_hpack_state)

    # Send HEADERS frame with END_HEADERS flag only (0x04)
    headers_frame =
      build_frame(@frame_type_headers, 0x04, stream_id, IO.iodata_to_binary(encoded_headers))

    socket_send(state, headers_frame)

    # Send DATA frames, respecting peer's max_frame_size
    # Split body into chunks if needed
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)
    send_data_frames(state, stream_id, body_binary, max_frame_size)

    Logger.debug(
      "[HTTP/2] Sent response #{response.status} on stream #{stream_id} with body size: #{byte_size(body_binary)} bytes, content-encoding: #{inspect(response.headers["content-encoding"])}"
    )

    # Return updated state with new HPACK state
    %{state | send_hpack_state: new_send_hpack_state}
  end

  # Send DATA frames, chunking body if it exceeds max_frame_size
  # Only the last frame gets END_STREAM flag
  defp send_data_frames(state, stream_id, body, max_frame_size)
       when byte_size(body) <= max_frame_size do
    # Body fits in a single frame, send with END_STREAM
    data_frame = build_frame(@frame_type_data, 0x01, stream_id, body)
    socket_send(state, data_frame)
  end

  defp send_data_frames(state, stream_id, body, max_frame_size) do
    # Body is too large, need to chunk it
    body_size = byte_size(body)

    # Send all chunks except the last without END_STREAM flag
    send_data_chunks(state, stream_id, body, max_frame_size, 0, body_size)
  end

  defp send_data_chunks(state, stream_id, body, max_frame_size, offset, total_size)
       when offset + max_frame_size >= total_size do
    # Last chunk, send with END_STREAM flag
    remaining = total_size - offset
    chunk = binary_part(body, offset, remaining)
    data_frame = build_frame(@frame_type_data, 0x01, stream_id, chunk)
    socket_send(state, data_frame)

    Logger.debug("[HTTP/2] Sent final DATA chunk: #{remaining} bytes (END_STREAM)")
  end

  defp send_data_chunks(state, stream_id, body, max_frame_size, offset, total_size) do
    # Not the last chunk, send without END_STREAM flag
    chunk = binary_part(body, offset, max_frame_size)
    data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
    socket_send(state, data_frame)

    Logger.debug("[HTTP/2] Sent DATA chunk: #{max_frame_size} bytes")

    # Continue with next chunk
    send_data_chunks(state, stream_id, body, max_frame_size, offset + max_frame_size, total_size)
  end

  defp send_simple_error_response(state, stream_id, status_code, message) do
    # Encode response headers using HPACK
    response_headers = [
      {:store, ":status", to_string(status_code)},
      {:store, "content-type", "text/plain"},
      {:store, "content-length", to_string(byte_size(message))}
    ]

    # HPAX.encode returns {encoded_headers, new_state} tuple
    {encoded_headers, new_send_hpack_state} =
      HPAX.encode(response_headers, state.send_hpack_state)

    # Send HEADERS frame with END_HEADERS flag only (0x04)
    # Do NOT set END_STREAM here since we're sending a DATA frame after
    headers_frame =
      build_frame(@frame_type_headers, 0x04, stream_id, IO.iodata_to_binary(encoded_headers))

    socket_send(state, headers_frame)

    # Send DATA frames, respecting peer's max_frame_size
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)
    send_data_frames(state, stream_id, message, max_frame_size)

    Logger.debug("[HTTP/2] Sent HPACK-encoded response #{status_code} on stream #{stream_id}")

    # Return updated HPACK state
    new_send_hpack_state
  end

  # Socket abstraction helpers to support both TCP and SSL sockets

  defp socket_send(%State{socket: socket, socket_type: :ssl}, data) do
    :ssl.send(socket, data)
  end

  defp socket_send(%State{socket: socket, socket_type: :gen_tcp}, data) do
    :gen_tcp.send(socket, data)
  end

  defp socket_close(%State{socket: socket, socket_type: :ssl}) do
    :ssl.close(socket)
  end

  defp socket_close(%State{socket: socket, socket_type: :gen_tcp}) do
    :gen_tcp.close(socket)
  end

  # Helper functions for routing rules

  defp extract_rule_overrides([]), do: %{}

  defp extract_rule_overrides(matching_rules) do
    # First matching rule wins for configuration overrides
    case List.first(matching_rules) do
      nil ->
        %{}

      rule ->
        metadata = Map.get(rule, :metadata, %{})

        %{}
        |> maybe_put(:retry_policy, parse_retry_policy(metadata["retry_policy"]))
        |> maybe_put(:timeout_ms, parse_timeout(metadata["timeout_ms"]))
        |> maybe_put(:protocol_preference, parse_protocol(metadata["protocol_preference"]))
        |> maybe_put(:websocket_enabled, parse_boolean(metadata["websocket_enabled"]))
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp parse_retry_policy(nil), do: nil
  defp parse_retry_policy(value) when is_binary(value), do: String.to_existing_atom(value)
  defp parse_retry_policy(value) when is_atom(value), do: value

  defp parse_timeout(nil), do: nil
  defp parse_timeout(value) when is_binary(value), do: String.to_integer(value)
  defp parse_timeout(value) when is_integer(value), do: value

  defp parse_protocol(nil), do: nil
  defp parse_protocol(value) when is_binary(value), do: String.to_existing_atom(value)
  defp parse_protocol(value) when is_atom(value), do: value

  defp parse_boolean(nil), do: nil
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(value) when is_boolean(value), do: value
end
