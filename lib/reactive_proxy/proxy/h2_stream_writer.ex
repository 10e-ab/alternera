defmodule ReactiveProxy.Proxy.H2StreamWriter do
  @moduledoc """
  Per-stream writer process for HTTP/2 responses.

  Handles the complete lifecycle of writing a response to a client:
  - Receives status, headers, data from upstream callback
  - Writes HEADERS frame (via HPAXWriterAgent for HPACK encoding)
  - Writes DATA frames directly to socket
  - Manages response collector for recording
  - Reports final state on completion

  ## Architecture

  This replaces the ETS-based state coordination with a simple process:

  ```
  MintHttp2Pool callback → send(writer, msg) → Writer process → ssl.send()
  ```

  Benefits:
  - Callback is trivial: `fn msg -> send(writer, msg) end`
  - All state in one process (no ETS)
  - Natural cleanup when process exits
  - Easy to understand and maintain

  ## Backpressure (Watermark-based Flow Control)

  Instead of blocking the callback (which blocks MintHttp2Pool), we use
  watermark-based flow control:

  1. Callback always sends async (never blocks)
  2. Writer checks mailbox size before each receive
  3. When mailbox >= HIGH_WATERMARK, signal pool to pause (passive mode)
  4. When mailbox <= LOW_WATERMARK, signal pool to resume (active mode)

  This provides bounded memory (max mailbox = HIGH_WATERMARK * chunk_size)
  without blocking the callback or causing head-of-line blocking.
  """

  require Logger

  alias ReactiveProxy.Proxy.FlowControl.Config, as: FlowControlConfig
  alias ReactiveProxy.Proxy.HPAXWriterAgent
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.StreamingBodyCollector

  @frame_type_data 0x00
  @frame_type_rst_stream 0x03

  defstruct [
    :socket,
    :socket_type,
    :connection_id,
    :stream_id,
    :parent_pid,
    :tenant_id,
    :max_frame_size,
    :decompression_enabled,
    :process_start_time,
    :request_host,
    :save_large_payload_domains,
    # Outbound HTTP/2 flow control (to client)
    # Connection-level window shared via :atomics (all streams on this connection)
    :outbound_window,
    # Pool info - received via callback from MintHttp2Pool
    pool_pid: nil,
    upstream_ref: nil,
    status: nil,
    headers: nil,
    headers_written: false,
    collector: nil,
    bytes_sent: 0,
    write_error: nil,
    trailers: [],
    prepared_request: nil,
    request_start_time: nil,
    backpressure_sent: false,
    # Byte-based flow control (replaces message-count watermarks)
    buffer_bytes: 0,
    # Write batching - accumulate frames before flushing to reduce syscalls
    write_buffer: [],
    write_buffer_size: 0,
    # Cached config values (avoid Application.get_env on every chunk)
    high_watermark_bytes: 524_288,
    low_watermark_bytes: 65_536,
    batch_threshold_bytes: 65_536,
    flow_control_poll_ms: 200,
    # Stream-level window (local to this writer)
    stream_window: 65_535
  ]

  @doc """
  Start a writer process for a stream.

  Returns `{:ok, pid}` on success.

  The writer should be started BEFORE making the upstream request,
  so the callback can immediately forward messages to it.

  ## Options

    * `:parent_pid` - Required. PID to notify on completion
    * `:connection_id` - Required. Connection identifier
    * `:stream_id` - Required. Stream identifier
    * `:socket` - Required. Client socket for writing
    * `:socket_type` - Required. :ssl or :gen_tcp
    * `:tenant_id` - Optional. Tenant identifier
    * `:max_frame_size` - Optional. Max HTTP/2 frame size (default 16384)
    * `:decompression_enabled` - Optional. Enable response decompression (default true)
    * `:process_start_time` - Optional. Request start time for telemetry
    * `:request_host` - Optional. Request host for file storage domain matching
    * `:save_large_payload_domains` - Optional. List of domains that allow file storage

  Note: pool_pid and upstream_ref are received via the callback from MintHttp2Pool
  (as `{:pool_info, pool_pid, upstream_ref}`) and are used for backpressure signaling.
  """
  def start_link(opts) do
    parent_pid = Keyword.fetch!(opts, :parent_pid)
    connection_id = Keyword.fetch!(opts, :connection_id)
    stream_id = Keyword.fetch!(opts, :stream_id)
    socket = Keyword.fetch!(opts, :socket)
    socket_type = Keyword.fetch!(opts, :socket_type)
    tenant_id = Keyword.get(opts, :tenant_id)
    max_frame_size = Keyword.get(opts, :max_frame_size, 16_384)
    decompression_enabled = Keyword.get(opts, :decompression_enabled, true)
    process_start_time = Keyword.get(opts, :process_start_time)
    request_host = Keyword.get(opts, :request_host)
    save_large_payload_domains = Keyword.get(opts, :save_large_payload_domains, [])
    outbound_window = Keyword.fetch!(opts, :outbound_window)
    stream_window = Keyword.get(opts, :stream_window, 65_535)

    # Cache config values at startup to avoid Application.get_env on every chunk
    flow_config = FlowControlConfig.config()

    state = %__MODULE__{
      socket: socket,
      socket_type: socket_type,
      connection_id: connection_id,
      stream_id: stream_id,
      parent_pid: parent_pid,
      tenant_id: tenant_id,
      max_frame_size: max_frame_size,
      decompression_enabled: decompression_enabled,
      process_start_time: process_start_time,
      request_host: request_host,
      save_large_payload_domains: save_large_payload_domains,
      high_watermark_bytes: Map.get(flow_config, :writer_high_watermark_bytes, 524_288),
      low_watermark_bytes: Map.get(flow_config, :writer_low_watermark_bytes, 65_536),
      batch_threshold_bytes: Map.get(flow_config, :write_batch_threshold_bytes, 65_536),
      flow_control_poll_ms: flow_control_poll_ms(),
      outbound_window: outbound_window,
      stream_window: stream_window
    }

    pid =
      spawn(fn ->
        # Monitor the HTTP/2 handler so we can exit early if connection closes
        Process.monitor(parent_pid)
        loop(state)
      end)

    {:ok, pid}
  end

  @doc """
  Build a callback that forwards messages to the writer.

  All messages are sent asynchronously (non-blocking). Backpressure is handled
  via watermark-based flow control: when the writer's mailbox gets too full,
  it signals the pool to switch to passive mode (stop reading from upstream).

  This approach:
  - Never blocks the callback (no head-of-line blocking in MintHttp2Pool)
  - Provides bounded memory (mailbox size limited by watermarks)
  - Propagates backpressure to upstream via TCP flow control
  """
  def build_callback(writer_pid) do
    fn msg ->
      # Always async - watermarks handle backpressure
      send(writer_pid, {:upstream, msg})
      :ok
    end
  end

  # Main loop - receives messages and processes them
  # Checks watermarks before each receive to signal backpressure if needed
  defp loop(state) do
    # Check byte-based watermarks and signal backpressure if needed
    state = check_watermarks(state)

    # Flush write buffer on empty mailbox (reduces latency for small responses)
    state =
      case Process.info(self(), :message_queue_len) do
        {:message_queue_len, 0} when state.write_buffer_size > 0 ->
          flush_write_buffer(state)

        _ ->
          state
      end

    receive do
      # Pool info - received first from MintHttp2Pool for backpressure signaling
      {:upstream, {:pool_info, pool_pid, upstream_ref}} ->
        loop(%{state | pool_pid: pool_pid, upstream_ref: upstream_ref})

      # Data chunks (async - backpressure via watermarks)
      {:upstream, {:data, chunk}} ->
        state = handle_data(state, chunk)
        loop(state)

      {:upstream, {:status, status}} ->
        loop(%{state | status: status})

      {:upstream, {:headers, headers}} ->
        state = handle_headers(state, headers)
        loop(state)

      {:upstream, {:trailers, trailers}} ->
        loop(%{state | trailers: state.trailers ++ trailers})

      {:upstream, {:recording_info, prepared_request, request_start_time}} ->
        loop(%{
          state
          | prepared_request: prepared_request,
            request_start_time: request_start_time
        })

      {:upstream, {:done, upstream_result}} ->
        # Signal resume before exiting to ensure pool is in active mode
        if state.backpressure_sent and state.pool_pid do
          send(
            state.pool_pid,
            {:stream_backpressure, state.connection_id, state.upstream_ref, :resume}
          )
        end

        handle_done(state, upstream_result)

      {:stop, reason} ->
        # Signal resume before exiting
        if state.backpressure_sent and state.pool_pid do
          send(
            state.pool_pid,
            {:stream_backpressure, state.connection_id, state.upstream_ref, :resume}
          )
        end

        handle_stop(state, reason)

      {:get_state, from} ->
        send(from, {:writer_state, state})
        loop(state)

      # Parent (HTTP/2 handler) died - connection is closed, exit gracefully
      {:DOWN, _ref, :process, parent_pid, reason} when parent_pid == state.parent_pid ->
        Logger.debug(
          "[H2StreamWriter] Parent died (#{inspect(reason)}), exiting for #{state.connection_id}:#{state.stream_id}"
        )

        # Signal resume before exiting if we had backpressure active
        if state.backpressure_sent and state.pool_pid do
          send(
            state.pool_pid,
            {:stream_backpressure, state.connection_id, state.upstream_ref, :resume}
          )
        end

        # Exit normally - no need to send completion since parent is gone
        :ok
    end
  end

  # Check byte-based watermarks and signal backpressure
  # Only signals if pool_pid is set (received via :pool_info message)
  # Uses cached config values to avoid Application.get_env overhead
  defp check_watermarks(%{pool_pid: nil} = state), do: state

  defp check_watermarks(state) do
    cond do
      # High watermark: signal pool to pause reading upstream
      state.buffer_bytes >= state.high_watermark_bytes and not state.backpressure_sent ->
        Logger.debug(
          "[H2StreamWriter] High watermark reached (#{state.buffer_bytes} >= #{state.high_watermark_bytes} bytes) for stream #{state.stream_id}, signaling pause"
        )

        send(
          state.pool_pid,
          {:stream_backpressure, state.connection_id, state.upstream_ref, :pause}
        )

        %{state | backpressure_sent: true}

      # Low watermark: signal pool to resume reading upstream
      state.buffer_bytes <= state.low_watermark_bytes and state.backpressure_sent ->
        Logger.debug(
          "[H2StreamWriter] Low watermark reached (#{state.buffer_bytes} <= #{state.low_watermark_bytes} bytes) for stream #{state.stream_id}, signaling resume"
        )

        send(
          state.pool_pid,
          {:stream_backpressure, state.connection_id, state.upstream_ref, :resume}
        )

        %{state | backpressure_sent: false}

      true ->
        state
    end
  end

  # Handle headers - write HEADERS frame to client, initialize collector
  defp handle_headers(state, headers) do
    status = state.status || 200

    case write_headers_frame(state, status, headers) do
      {:ok, :written, max_frame_size} ->
        # Initialize collector for response body capture
        collector = init_collector(state, headers)

        %{
          state
          | headers: headers,
            headers_written: true,
            collector: collector,
            max_frame_size: max_frame_size
        }

      {:error, :agent_not_found} ->
        # Expected during connection teardown - log at debug level, not error
        Logger.debug(
          "[H2StreamWriter] Headers write skipped - connection closed for #{state.connection_id}:#{state.stream_id}"
        )

        %{state | write_error: :connection_closed}

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] Headers write failed for #{state.connection_id}:#{state.stream_id}: #{inspect(reason)}"
        )

        %{state | write_error: reason}
    end
  end

  # Handle data chunk - write DATA frame to client
  defp handle_data(%{write_error: error} = state, _chunk) when error != nil do
    # Skip writing if we already had an error
    state
  end

  defp handle_data(%{headers_written: false} = state, _chunk) do
    # Headers not written yet - this shouldn't happen in HTTP/2
    Logger.warning(
      "[H2StreamWriter] Data received before headers for #{state.stream_id}, ignoring"
    )

    state
  end

  defp handle_data(state, chunk) do
    chunk_size = byte_size(chunk)

    # Update collector (for recording)
    collector = update_collector(state.collector, chunk)

    # Accumulate in write buffer for batching (reduces syscalls)
    state = %{
      state
      | collector: collector,
        write_buffer: [chunk | state.write_buffer],
        write_buffer_size: state.write_buffer_size + chunk_size,
        buffer_bytes: state.buffer_bytes + chunk_size
    }

    # Flush if batch threshold exceeded (uses cached config)
    if state.write_buffer_size >= state.batch_threshold_bytes do
      flush_write_buffer(state)
    else
      state
    end
  end

  # Flush accumulated write buffer to socket
  # When called with end_stream: true, returns {state, :flushed | :empty}
  # so the caller knows whether END_STREAM was included in the flush.
  defp flush_write_buffer(state, opts \\ [])

  defp flush_write_buffer(%{write_buffer_size: 0} = state, opts) do
    if Keyword.get(opts, :end_stream, false) do
      {state, :empty}
    else
      state
    end
  end

  defp flush_write_buffer(state, opts) do
    end_stream = Keyword.get(opts, :end_stream, false)

    # Build single binary from accumulated chunks (reverse to correct order)
    data = state.write_buffer |> Enum.reverse() |> IO.iodata_to_binary()
    bytes_to_send = state.write_buffer_size

    # Clear write buffer first (we own the data now)
    state = %{state | write_buffer: [], write_buffer_size: 0}

    # Write with flow control - may split data across multiple WINDOW_UPDATE cycles
    case do_write_data(state, data, end_stream) do
      {:ok, state} ->
        # Signal pool that data was sent
        if state.pool_pid && state.upstream_ref do
          send(
            state.pool_pid,
            {:data_sent, state.connection_id, state.upstream_ref, bytes_to_send}
          )
        end

        updated_state = %{
          state
          | buffer_bytes: max(0, state.buffer_bytes - bytes_to_send),
            bytes_sent: state.bytes_sent + bytes_to_send
        }

        if end_stream, do: {updated_state, :flushed}, else: updated_state

      {:error, reason, state} ->
        Logger.error(
          "[H2StreamWriter] Data write failed for stream #{state.stream_id}: #{inspect(reason)}, " <>
            "failed_bytes=#{bytes_to_send}, bytes_sent_so_far=#{state.bytes_sent}"
        )

        error_state = %{state | write_error: reason}
        if end_stream, do: {error_state, :flushed}, else: error_state
    end
  end

  # Handle completion - write END_STREAM, notify parent
  # If headers weren't sent via callback (HTTP/1.1 fallback), write the full response
  defp handle_done(state, upstream_result) do
    done_start = System.monotonic_time(:microsecond)

    # If trailers are present, flush data WITHOUT END_STREAM, then send trailing HEADERS.
    # Otherwise flush WITH END_STREAM as usual.
    #
    # IMPORTANT: Flush BEFORE notifying the parent. If we notify first, the
    # handler removes this writer from active_writers. Any WINDOW_UPDATEs
    # arriving during the flush would be silently dropped, causing a 10s
    # flow control timeout for payloads > 64KB.
    has_trailers = state.trailers != [] and state.headers_written

    {state, flush_result} = flush_write_buffer(state, end_stream: not has_trailers)

    state =
      if has_trailers do
        write_trailing_headers(state, upstream_result)
      else
        finalize_stream(state, flush_result, upstream_result)
      end

    # Notify parent AFTER all data (including END_STREAM) has been written.
    # This ordering (flush → notify) prevents WINDOW_UPDATE drops that cause
    # 10s flow-control timeouts. The handler's drain_pending_completions
    # (called at the top of handle_headers_frame) covers the loopback race
    # where the client sees END_STREAM and sends new HEADERS before this
    # notification arrives — see handle_headers_frame/2 for details.
    task_complete_time = System.monotonic_time(:microsecond)

    send(
      state.parent_pid,
      {:stream_writer_complete, state.stream_id, upstream_result, task_complete_time,
       build_result(state)}
    )

    # Measure completion overhead (flush + END_STREAM/RST_STREAM)
    done_duration = System.monotonic_time(:microsecond) - done_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_writer_completion],
      %{duration: done_duration},
      %{stream_id: state.stream_id, bytes_sent: state.bytes_sent, tenant_id: state.tenant_id}
    )
  end

  # Dispatch completion action based on whether headers were already sent and the upstream result.
  defp finalize_stream(
         %{headers_written: false} = state,
         _flush_result,
         {:ok, %Response{} = response}
       ) do
    # HTTP/1.1 fallback case - callback wasn't called, write full response
    write_full_response(state, response)
  end

  defp finalize_stream(
         %{headers_written: true} = state,
         _flush_result,
         {:ok, %Response{body: body} = response}
       )
       when is_binary(body) and byte_size(body) > 0 do
    # HTTP/1.1 fallback after HTTP/2 partial data - data corruption risk.
    # We've already sent HTTP/2 headers/data but timed out and fell back to HTTP/1.1.
    # Send RST_STREAM to signal an internal error instead of corrupt data.
    Logger.warning(
      "[H2StreamWriter] HTTP/1.1 fallback after HTTP/2 partial data for stream #{state.stream_id}. " <>
        "Sent #{state.bytes_sent} bytes before timeout, fallback has #{byte_size(response.body)} bytes. " <>
        "Sending RST_STREAM to avoid data corruption."
    )

    send_rst_stream_logged(state)
    %{state | write_error: :http1_fallback_after_partial_data}
  end

  defp finalize_stream(%{headers_written: true} = state, flush_result, {:ok, %Response{}}) do
    # HTTP/2 streaming completed normally (body empty because it was sent via callback).
    # END_STREAM was already included in the last DATA frame if buffer was flushed.
    # Only send separate empty END_STREAM if buffer was empty (no data to piggyback on).
    if state.write_error == nil and flush_result == :empty do
      send_end_stream_logged(state)
    else
      state
    end
  end

  defp finalize_stream(%{headers_written: true} = state, _flush_result, {:error, _reason}) do
    # HTTP/2 streaming had an error - already sent partial data
    send_rst_stream_logged(state)
    state
  end

  defp finalize_stream(
         %{headers_written: false} = state,
         _flush_result,
         {:error, {status_code, message}}
       )
       when is_integer(status_code) do
    write_error_response(state, status_code, message)
  end

  defp finalize_stream(%{headers_written: false} = state, _flush_result, {:error, reason}) do
    error_message = format_error_message(reason)
    write_error_response(state, 502, error_message)
  end

  defp send_rst_stream_logged(state) do
    case write_rst_stream(state, 0x02) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("[H2StreamWriter] RST_STREAM send failed: #{inspect(reason)}")
    end
  end

  defp send_end_stream_logged(state) do
    case write_end_stream(state) do
      :ok ->
        state

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] END_STREAM send failed for stream #{state.stream_id}: #{inspect(reason)}"
        )

        %{state | write_error: reason}
    end
  end

  # Write trailing HEADERS frame with END_STREAM after all DATA frames.
  # Called from handle_done when upstream sent trailers.
  # If the upstream result is an error, fall back to finalize_stream error handling
  # (RST_STREAM) rather than writing trailing headers for a failed response.
  defp write_trailing_headers(state, {:error, _} = upstream_result) do
    finalize_stream(state, :empty, upstream_result)
  end

  defp write_trailing_headers(state, _upstream_result) do
    case HPAXWriterAgent.encode_and_write_trailing_headers(
           state.connection_id,
           state.stream_id,
           state.trailers
         ) do
      {:ok, :written} ->
        state

      {:error, :agent_not_found} ->
        Logger.debug(
          "[H2StreamWriter] Trailing headers skipped - connection closed for #{state.connection_id}:#{state.stream_id}"
        )

        %{state | write_error: :connection_closed}

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] Trailing headers write failed for stream #{state.stream_id}: #{inspect(reason)}" <>
            " — sending RST_STREAM (DATA frames already flushed without END_STREAM)"
        )

        # DATA frames were already sent without END_STREAM; send RST_STREAM so
        # the client doesn't hang waiting for stream termination.
        write_rst_stream(state, 0x02)
        %{state | write_error: reason}
    end
  end

  # Write a full response (for HTTP/1.1 fallback where streaming callback wasn't used)
  defp write_full_response(state, response) do
    headers = response_headers_to_list(response.headers)
    status = response.status

    case write_headers_frame(state, status, headers) do
      {:ok, :written, max_frame_size} ->
        collector = init_collector(state, headers)
        state = %{state | max_frame_size: max_frame_size}

        {state, collector, bytes_sent, write_error} =
          write_response_body(state, collector, response.body)

        response_trailers = response.trailers || []

        write_error =
          if write_error == nil and response_trailers != [] do
            # Send trailing HEADERS with END_STREAM instead of a bare END_STREAM frame
            case HPAXWriterAgent.encode_and_write_trailing_headers(
                   state.connection_id,
                   state.stream_id,
                   response_trailers
                 ) do
              {:ok, :written} ->
                nil

              {:error, reason} ->
                # Trailing HEADERS write failed — send RST_STREAM so the client
                # receives a clean error instead of the stream silently hanging open.
                finalize_response_stream(state, reason)
                reason
            end
          else
            finalize_response_stream(state, write_error)
            write_error
          end

        %{
          state
          | status: status,
            headers: headers,
            headers_written: true,
            trailers: response_trailers,
            collector: collector,
            bytes_sent: bytes_sent,
            write_error: write_error
        }

      {:error, :agent_not_found} ->
        Logger.debug(
          "[H2StreamWriter] Fallback response skipped - connection closed for #{state.connection_id}:#{state.stream_id}"
        )

        %{state | write_error: :connection_closed}

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] Headers write failed for fallback response: #{inspect(reason)}"
        )

        %{state | write_error: reason}
    end
  end

  defp write_response_body(state, collector, {:stream_file, file_path, size}) do
    Logger.debug("[H2StreamWriter] Streaming file-backed body: #{file_path} (#{size} bytes)")

    stream_file_to_client(state, collector, file_path)
  end

  defp write_response_body(state, collector, binary)
       when is_binary(binary) and byte_size(binary) > 0 do
    updated_collector = update_collector(collector, binary)

    case do_write_data(state, binary) do
      {:ok, updated_state} ->
        {updated_state, updated_collector, byte_size(binary), nil}

      {:error, reason, updated_state} ->
        Logger.error("[H2StreamWriter] Data write failed: #{inspect(reason)}")
        {updated_state, updated_collector, 0, reason}
    end
  end

  defp write_response_body(state, collector, _empty), do: {state, collector, 0, nil}

  defp finalize_response_stream(state, nil), do: write_end_stream(state)

  defp finalize_response_stream(state, write_error) do
    Logger.warning(
      "[H2StreamWriter] write_full_response stream #{state.stream_id} had write_error=#{inspect(write_error)}, " <>
        "sending RST_STREAM instead of END_STREAM"
    )

    write_rst_stream(state, 0x02)
  end

  # Write an error response when no headers have been sent yet
  # Used for early errors like "HTTP/2 not allowed" or upstream connection failures
  defp write_error_response(state, status_code, message) do
    headers = [
      {"content-type", "text/plain; charset=utf-8"},
      {"content-length", Integer.to_string(byte_size(message))}
    ]

    case write_headers_frame(state, status_code, headers) do
      {:ok, :written, max_frame_size} ->
        state = %{state | max_frame_size: max_frame_size}

        write_result =
          if byte_size(message) > 0 do
            write_data_frames(state, message)
          else
            :ok
          end

        write_error =
          case write_result do
            :ok -> nil
            {:error, reason} -> reason
          end

        # Write END_STREAM
        if write_error == nil do
          write_end_stream(state)
        end

        %{
          state
          | status: status_code,
            headers: headers,
            headers_written: true,
            bytes_sent: byte_size(message),
            write_error: write_error
        }

      {:error, :agent_not_found} ->
        # Expected during connection teardown
        Logger.debug(
          "[H2StreamWriter] Error response skipped - connection closed for #{state.connection_id}:#{state.stream_id}"
        )

        %{state | write_error: :connection_closed}

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] Headers write failed for error response: #{inspect(reason)}"
        )

        %{state | write_error: reason}
    end
  end

  # Format error message for generic errors
  defp format_error_message(reason) when is_binary(reason), do: reason

  defp format_error_message(reason) do
    "Upstream error: #{inspect(reason)}"
  end

  # Stream file contents to client in chunks (for file-backed mock responses)
  @file_stream_chunk_size 64 * 1024

  defp stream_file_to_client(state, collector, file_path) do
    case File.open(file_path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          do_stream_file_chunks(state, collector, file, 0)
        after
          File.close(file)
        end

      {:error, reason} ->
        Logger.error("[H2StreamWriter] Failed to open file #{file_path}: #{inspect(reason)}")
        {state, collector, 0, {:file_open_failed, reason}}
    end
  end

  defp do_stream_file_chunks(state, collector, file, bytes_sent) do
    case IO.binread(file, @file_stream_chunk_size) do
      :eof ->
        {state, collector, bytes_sent, nil}

      {:error, reason} ->
        Logger.error("[H2StreamWriter] File read error: #{inspect(reason)}")
        {state, collector, bytes_sent, {:file_read_failed, reason}}

      chunk when is_binary(chunk) ->
        chunk_size = byte_size(chunk)
        updated_collector = update_collector(collector, chunk)

        case do_write_data(state, chunk) do
          {:ok, updated_state} ->
            do_stream_file_chunks(
              updated_state,
              updated_collector,
              file,
              bytes_sent + chunk_size
            )

          {:error, reason, updated_state} ->
            Logger.error(
              "[H2StreamWriter] Data write failed during file stream: #{inspect(reason)}"
            )

            {updated_state, updated_collector, bytes_sent, reason}
        end
    end
  end

  # Convert Response headers map to list format
  defp response_headers_to_list(headers) when is_map(headers) do
    Enum.flat_map(headers, fn {key, values} ->
      case values do
        [single] -> [{key, single}]
        multiple when is_list(multiple) -> Enum.map(multiple, &{key, &1})
        single when is_binary(single) -> [{key, single}]
      end
    end)
  end

  defp response_headers_to_list(headers) when is_list(headers), do: headers

  # Handle stop (e.g., upstream error before completion)
  defp handle_stop(state, reason) do
    Logger.debug("[H2StreamWriter] Stopped: #{inspect(reason)}")
    send(state.parent_pid, {:stream_writer_stopped, state.stream_id, reason, build_result(state)})
  end

  # Build result to send to parent
  # Note: Uses field names matching :stream_complete_direct for compatibility
  defp build_result(state) do
    %{
      prepared_request: state.prepared_request,
      request_start_time: state.request_start_time,
      process_start_time: state.process_start_time,
      bytes_sent: state.bytes_sent,
      headers_written: state.headers_written,
      direct_write_error: state.write_error,
      tenant_id: state.tenant_id,
      response_collector: state.collector,
      response_headers: state.headers
    }
  end

  # Initialize response collector for body capture
  defp init_collector(state, headers) do
    record_id = Uniq.UUID.uuid7()
    content_type = get_header(headers, "content-type")
    content_encoding = get_header(headers, "content-encoding")

    StreamingBodyCollector.start_collection(record_id,
      content_type: content_type,
      content_encoding: content_encoding,
      tenant_id: state.tenant_id,
      decompression_enabled: state.decompression_enabled,
      request_host: state.request_host,
      save_large_payload_domains: state.save_large_payload_domains
    )
  end

  # Update collector with chunk (with early-exit optimization)
  defp update_collector(nil, _chunk), do: nil

  defp update_collector(collector, chunk) do
    if collector.truncated_at_inline_threshold do
      # Already stopped - just update wire size
      %{collector | original_size: collector.original_size + byte_size(chunk)}
    else
      case StreamingBodyCollector.add_chunk(collector, chunk) do
        {:ok, updated} -> updated
        {:stop_collecting, _reason, partial} -> partial
        {:error, _reason} -> collector
      end
    end
  end

  # Write HEADERS frame using HPAXWriterAgent
  defp write_headers_frame(state, status, headers) do
    HPAXWriterAgent.encode_and_write_headers(
      state.connection_id,
      state.stream_id,
      status,
      headers,
      tenant_id: state.tenant_id
    )
  end

  # Write DATA with HTTP/2 outbound flow control
  # Respects both connection-level (atomics) and stream-level windows
  # Returns {:ok, updated_state} or {:error, reason, updated_state}
  # end_stream flag is passed through to write_data_frames for the final frame
  defp do_write_data(state, data, end_stream \\ false)

  defp do_write_data(%{write_error: error} = state, _data, _end_stream) when error != nil do
    {:error, error, state}
  end

  defp do_write_data(state, data, _end_stream) when byte_size(data) == 0, do: {:ok, state}

  defp do_write_data(state, data, end_stream) do
    data_size = byte_size(data)

    # Check stream window first (local to this writer, no race)
    if state.stream_window <= 0 do
      wait_and_retry_write(state, data, end_stream)
    else
      # Try to atomically consume connection window
      # Use min of stream window and data size as the desired amount
      want = min(data_size, state.stream_window)
      got = consume_connection_window(state.outbound_window, want)

      cond do
        got >= data_size ->
          # Enough window for all data - apply end_stream on the last frame
          state = %{state | stream_window: state.stream_window - data_size}

          case write_data_frames(state, data, end_stream) do
            :ok -> {:ok, state}
            {:error, reason} -> {:error, reason, state}
          end

        got > 0 ->
          # Partial window - send what fits without end_stream, retry remaining
          write_partial_and_continue(state, data, data_size, got, end_stream)

        true ->
          # No connection window available - wait for WINDOW_UPDATE
          wait_and_retry_write(state, data, end_stream)
      end
    end
  end

  defp wait_and_retry_write(state, data, end_stream) do
    state = wait_for_window_update(state)

    if state.write_error do
      {:error, state.write_error, state}
    else
      do_write_data(state, data, end_stream)
    end
  end

  defp write_partial_and_continue(state, data, data_size, got, end_stream) do
    to_send = binary_part(data, 0, got)
    remaining = binary_part(data, got, data_size - got)
    state = %{state | stream_window: state.stream_window - got}

    # Partial send never carries end_stream - only the final send does
    case write_data_frames(state, to_send) do
      :ok -> wait_and_retry_write(state, remaining, end_stream)
      {:error, reason} -> {:error, reason, state}
    end
  end

  # Atomically consume connection window bytes.
  # Returns the number of bytes actually consumed (may be less than requested, or 0).
  defp consume_connection_window(outbound_window, requested) when requested > 0 do
    # Optimistic subtract - atomic operation
    new_val = :atomics.sub_get(outbound_window, 1, requested)

    if new_val >= 0 do
      # Success - we got the full amount
      requested
    else
      # Over-consumed due to concurrent writers - roll back
      :atomics.add(outbound_window, 1, requested)

      # Try with whatever is currently available
      current = :atomics.get(outbound_window, 1)

      if current > 0 do
        actual = min(current, requested)
        new_val2 = :atomics.sub_get(outbound_window, 1, actual)

        if new_val2 >= 0 do
          actual
        else
          # Still contended - roll back and report 0
          :atomics.add(outbound_window, 1, actual)
          0
        end
      else
        0
      end
    end
  end

  defp consume_connection_window(_outbound_window, _requested), do: 0

  # Poll interval for checking atomics when no messages arrive.
  # The connection window is updated via atomics (shared memory) by the handler,
  # but the notification message ({:connection_window_update}) is only sent to
  # writers in active_writers. If the writer is removed from active_writers
  # (e.g., due to a race), it won't receive messages but atomics will still be
  # updated. Polling ensures the writer notices the update.
  defp flow_control_poll_ms,
    do: Defaults.pool_internal(:flow_control_poll_ms, 200)

  defp wait_for_window_update(state) do
    timeout = FlowControlConfig.get(:flow_control_timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_for_window_update(state, deadline)
  end

  defp wait_for_window_update(state, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      handle_flow_control_timeout(state)
    else
      # Drain any pending WINDOW_UPDATE messages from the mailbox first.
      state = drain_window_updates(state)

      # Check that BOTH windows have capacity before returning.
      # Stream window is tracked locally; connection window is shared via atomics.
      conn_window = :atomics.get(state.outbound_window, 1)

      if state.stream_window > 0 and conn_window > 0 do
        state
      else
        # Use a short poll interval instead of blocking for the full timeout.
        # The connection window atomics are updated by the handler even if this
        # writer has been removed from active_writers (no messages sent).
        # Polling ensures we notice atomics updates without relying on messages.
        poll_ms = min(remaining, state.flow_control_poll_ms)

        receive do
          {:stream_window_update, increment} ->
            state = %{state | stream_window: state.stream_window + increment}
            state = drain_window_updates(state)

            if state.stream_window > 0 and :atomics.get(state.outbound_window, 1) > 0 do
              state
            else
              wait_for_window_update(state, deadline)
            end

          {:connection_window_update, _increment} ->
            # Increment is intentionally ignored — connection-level window is tracked
            # via :atomics (shared memory), not by summing message increments.
            # The actual available bytes are read from the atomic on the next
            # consume_connection_window call. This differs from {:stream_window_update}
            # which updates state.stream_window directly (per-writer, no atomics).
            state = drain_window_updates(state)

            if state.stream_window > 0 and :atomics.get(state.outbound_window, 1) > 0 do
              state
            else
              wait_for_window_update(state, deadline)
            end

          {:DOWN, _ref, :process, parent_pid, _reason} when parent_pid == state.parent_pid ->
            %{state | write_error: :connection_closed}
        after
          poll_ms ->
            # Re-check atomics — connection window may have been updated
            # without a message (writer not in active_writers).
            wait_for_window_update(state, deadline)
        end
      end
    end
  end

  defp handle_flow_control_timeout(state) do
    Logger.warning(
      "[H2StreamWriter] Flow control timeout conn=#{state.connection_id} stream=#{state.stream_id} " <>
        "(conn_window=#{:atomics.get(state.outbound_window, 1)}, stream_window=#{state.stream_window})"
    )

    # Send RST_STREAM so the client closes the stream immediately.
    # CANCEL (0x08) signals the server is abandoning the stream.
    case write_rst_stream(state, 0x08) do
      :ok ->
        :telemetry.execute(
          [:reactive_proxy, :inbound, :http2, :rst_stream_flow_timeout],
          %{count: 1},
          %{stream_id: state.stream_id, connection_id: state.connection_id}
        )

      {:error, reason} ->
        Logger.debug(
          "[H2StreamWriter] RST_STREAM send failed on flow control timeout: #{inspect(reason)}"
        )
    end

    %{state | write_error: :flow_control_timeout}
  end

  # Drain any additional pending WINDOW_UPDATE messages from the mailbox
  defp drain_window_updates(state) do
    receive do
      {:connection_window_update, _increment} ->
        drain_window_updates(state)

      {:stream_window_update, increment} ->
        drain_window_updates(%{state | stream_window: state.stream_window + increment})
    after
      0 -> state
    end
  end

  # Write DATA frames (may split into multiple frames based on max_frame_size)
  # Builds all frames as an iolist, then sends in a single socket call.
  # end_stream flag is applied to the last frame when true.
  defp write_data_frames(state, data, end_stream \\ false) do
    data_size = byte_size(data)

    if data_size <= state.max_frame_size do
      # Single frame - send directly
      frame = build_data_frame(state.stream_id, data, end_stream)
      socket_send(state.socket, state.socket_type, frame)
    else
      # Multiple frames - build iolist of all frames, send once
      frames = build_chunked_frames(state, data, 0, end_stream, [])
      socket_send(state.socket, state.socket_type, frames)
    end
  end

  # Build all chunked DATA frames into an iolist (reverse-accumulated, then reversed)
  defp build_chunked_frames(state, data, offset, end_stream, acc) do
    remaining = byte_size(data) - offset

    if remaining <= state.max_frame_size do
      # Last chunk - apply end_stream flag
      chunk = binary_part(data, offset, remaining)
      frame = build_data_frame(state.stream_id, chunk, end_stream)
      Enum.reverse([frame | acc])
    else
      chunk = binary_part(data, offset, state.max_frame_size)
      frame = build_data_frame(state.stream_id, chunk, false)
      build_chunked_frames(state, data, offset + state.max_frame_size, end_stream, [frame | acc])
    end
  end

  # Write END_STREAM frame
  defp write_end_stream(state) do
    frame = build_data_frame(state.stream_id, <<>>, true)
    socket_send(state.socket, state.socket_type, frame)
  end

  # Write RST_STREAM frame to abort the stream with an error code
  # Used when partial data was sent but stream cannot be completed normally
  # Error codes: 0x00=NO_ERROR, 0x01=PROTOCOL_ERROR, 0x02=INTERNAL_ERROR,
  #              0x07=REFUSED_STREAM, 0x08=CANCEL
  defp write_rst_stream(state, error_code) do
    # RST_STREAM frame: 4 bytes payload containing the error code
    frame = <<4::24, @frame_type_rst_stream::8, 0::8, 0::1, state.stream_id::31, error_code::32>>
    socket_send(state.socket, state.socket_type, frame)
  end

  # Build HTTP/2 DATA frame
  defp build_data_frame(stream_id, payload, end_stream) do
    flags = if end_stream, do: 0x01, else: 0x00
    length = byte_size(payload)
    <<length::24, @frame_type_data::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # Send to socket
  defp socket_send(socket, :ssl, data), do: :ssl.send(socket, data)
  defp socket_send(socket, :gen_tcp, data), do: :gen_tcp.send(socket, data)

  # Get header value from headers list
  defp get_header(headers, key) do
    lower_key = String.downcase(key)

    Enum.find_value(headers, fn
      {k, v} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == lower_key, do: v

      {k, [v | _]} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == lower_key, do: v

      _ ->
        nil
    end)
  end
end
