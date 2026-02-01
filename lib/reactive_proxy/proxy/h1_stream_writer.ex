defmodule ReactiveProxy.Proxy.H1StreamWriter do
  @moduledoc """
  Per-request writer process for HTTP/1.1 streaming responses.

  Handles the complete lifecycle of writing a streaming response to a client:
  - Receives status, headers, data from upstream callback
  - Writes HTTP/1.1 headers with chunked transfer encoding
  - Writes data chunks in chunked format
  - Manages response collector for recording
  - Reports final state on completion

  ## Architecture

  ```
  HttpClientAdapter callback → send(writer, msg) → Writer process → socket.send()
  ```

  Benefits:
  - Callback is trivial: `fn msg -> send(writer, msg) end`
  - All state in one process (no process dictionary)
  - Natural cleanup when process exits
  - Same pattern as H2StreamWriter
  """

  require Logger

  alias Plug.Conn.Status
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.StreamingBodyCollector

  defstruct [
    :socket,
    :transport,
    :parent_pid,
    :tenant_id,
    :request_id,
    :decompression_enabled,
    :process_start_time,
    :request_host,
    :save_large_payload_domains,
    status: nil,
    headers: nil,
    headers_written: false,
    collector: nil,
    bytes_sent: 0,
    write_error: nil,
    prepared_request: nil,
    request_start_time: nil
  ]

  @doc """
  Start a writer process for an HTTP/1.1 request.

  Returns `{:ok, pid}` on success.

  The writer should be started BEFORE making the upstream request,
  so the callback can immediately forward messages to it.
  """
  def start_link(opts) do
    parent_pid = Keyword.fetch!(opts, :parent_pid)
    socket = Keyword.fetch!(opts, :socket)
    transport = Keyword.fetch!(opts, :transport)
    request_id = Keyword.get(opts, :request_id, make_ref())
    tenant_id = Keyword.get(opts, :tenant_id)
    decompression_enabled = Keyword.get(opts, :decompression_enabled, true)
    process_start_time = Keyword.get(opts, :process_start_time)
    request_host = Keyword.get(opts, :request_host)
    save_large_payload_domains = Keyword.get(opts, :save_large_payload_domains, [])

    state = %__MODULE__{
      socket: socket,
      transport: transport,
      parent_pid: parent_pid,
      request_id: request_id,
      tenant_id: tenant_id,
      decompression_enabled: decompression_enabled,
      process_start_time: process_start_time,
      request_host: request_host,
      save_large_payload_domains: save_large_payload_domains
    }

    pid = spawn_link(fn -> loop(state) end)
    {:ok, pid}
  end

  @doc """
  Build a simple callback that forwards all messages to the writer.
  """
  def build_callback(writer_pid) do
    fn msg -> send(writer_pid, {:upstream, msg}) end
  end

  # Main loop - receives messages and processes them
  defp loop(state) do
    receive do
      {:upstream, {:status, status}} ->
        loop(%{state | status: status})

      {:upstream, {:headers, headers}} ->
        state = handle_headers(state, headers)
        loop(state)

      {:upstream, {:data, chunk}} ->
        state = handle_data(state, chunk)
        loop(state)

      {:upstream, {:recording_info, prepared_request, request_start_time}} ->
        loop(%{
          state
          | prepared_request: prepared_request,
            request_start_time: request_start_time
        })

      {:upstream, {:done, upstream_result}} ->
        handle_done(state, upstream_result)

      {:stop, reason} ->
        handle_stop(state, reason)

      {:get_state, from} ->
        send(from, {:writer_state, state})
        loop(state)
    end
  end

  # Handle headers - write HTTP/1.1 headers to client, initialize collector
  defp handle_headers(state, headers) do
    status = state.status || 200

    case write_response_headers(state, status, headers) do
      :ok ->
        collector = init_collector(state, headers)

        %{
          state
          | headers: headers,
            headers_written: true,
            collector: collector
        }

      {:error, reason} ->
        Logger.error("[H1StreamWriter] Headers write failed: #{inspect(reason)}")
        %{state | write_error: reason}
    end
  end

  # Handle data chunk - write chunked data to client
  defp handle_data(%{write_error: error} = state, _chunk) when error != nil do
    state
  end

  defp handle_data(%{headers_written: false} = state, chunk) do
    # Buffer data until headers arrive (shouldn't normally happen)
    Logger.warning("[H1StreamWriter] Data received before headers, buffering")
    buffer = Map.get(state, :buffer, [])
    Map.put(state, :buffer, [chunk | buffer])
  end

  defp handle_data(state, chunk) do
    collector = update_collector(state.collector, chunk)

    case write_chunk(state, chunk) do
      :ok ->
        %{state | collector: collector, bytes_sent: state.bytes_sent + byte_size(chunk)}

      {:error, reason} ->
        Logger.error("[H1StreamWriter] Data write failed: #{inspect(reason)}")
        %{state | collector: collector, write_error: reason}
    end
  end

  # Handle completion - write final chunk, notify parent
  defp handle_done(state, upstream_result) do
    state =
      case {state.headers_written, upstream_result} do
        {true, _} ->
          # Streaming completed - write final chunk
          if state.write_error == nil do
            write_final_chunk(state)
          end

          state

        {false, {:ok, %Response{} = response}} ->
          # Non-streaming response - write full response
          write_full_response(state, response)

        {false, {:error, _reason}} ->
          state
      end

    task_complete_time = System.monotonic_time(:microsecond)

    send(
      state.parent_pid,
      {:h1_writer_complete, state.request_id, upstream_result, task_complete_time,
       build_result(state)}
    )
  end

  # Write HTTP/1.1 response headers with chunked transfer encoding
  defp write_response_headers(state, status, headers) do
    status_text = Status.reason_phrase(status)

    # Filter out content-length and add transfer-encoding: chunked
    headers =
      Enum.reject(headers, fn {k, _} ->
        key = String.downcase(to_string(k))
        key == "content-length" or key == "transfer-encoding"
      end)

    header_lines =
      Enum.map(headers, fn {k, v} ->
        "#{k}: #{v}\r\n"
      end)

    response_data =
      IO.iodata_to_binary([
        "HTTP/1.1 #{status} #{status_text}\r\n",
        "transfer-encoding: chunked\r\n",
        header_lines,
        "\r\n"
      ])

    transport_send(state, response_data)
  end

  # Write a single chunk in HTTP/1.1 chunked encoding
  defp write_chunk(state, data) do
    chunk_size = byte_size(data)
    chunk_data = IO.iodata_to_binary([Integer.to_string(chunk_size, 16), "\r\n", data, "\r\n"])
    transport_send(state, chunk_data)
  end

  # Write final empty chunk to signal end of response
  defp write_final_chunk(state) do
    transport_send(state, "0\r\n\r\n")
  end

  # Write a full non-streaming response
  defp write_full_response(state, response) do
    status = response.status
    headers = response_headers_to_list(response.headers)
    body = response.body || ""
    body_binary = if is_binary(body), do: body, else: ""

    collector = init_collector(state, headers)

    collector =
      if byte_size(body_binary) > 0, do: update_collector(collector, body_binary), else: collector

    status_text = Status.reason_phrase(status)

    # Use content-length for non-streaming
    headers =
      Enum.reject(headers, fn {k, _} ->
        key = String.downcase(to_string(k))
        key == "content-length" or key == "transfer-encoding"
      end)

    header_lines = Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end)

    response_data =
      IO.iodata_to_binary([
        "HTTP/1.1 #{status} #{status_text}\r\n",
        "content-length: #{byte_size(body_binary)}\r\n",
        header_lines,
        "\r\n",
        body_binary
      ])

    case transport_send(state, response_data) do
      :ok ->
        %{
          state
          | status: status,
            headers: headers,
            headers_written: true,
            collector: collector,
            bytes_sent: byte_size(body_binary)
        }

      {:error, reason} ->
        Logger.error("[H1StreamWriter] Full response write failed: #{inspect(reason)}")
        %{state | write_error: reason, collector: collector}
    end
  end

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

  defp handle_stop(state, reason) do
    Logger.debug("[H1StreamWriter] Stopped: #{inspect(reason)}")
    send(state.parent_pid, {:h1_writer_stopped, state.request_id, reason, build_result(state)})
  end

  defp build_result(state) do
    %{
      prepared_request: state.prepared_request,
      request_start_time: state.request_start_time,
      process_start_time: state.process_start_time,
      bytes_sent: state.bytes_sent,
      headers_written: state.headers_written,
      write_error: state.write_error,
      tenant_id: state.tenant_id,
      response_collector: state.collector,
      response_headers: state.headers,
      response_status: state.status
    }
  end

  defp init_collector(state, headers) do
    record_id = Ecto.UUID.generate()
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

  defp update_collector(nil, _chunk), do: nil

  defp update_collector(collector, chunk) do
    if collector.truncated_at_inline_threshold do
      %{collector | original_size: collector.original_size + byte_size(chunk)}
    else
      case StreamingBodyCollector.add_chunk(collector, chunk) do
        {:ok, updated} -> updated
        {:stop_collecting, _reason, partial} -> partial
        {:error, _reason} -> collector
      end
    end
  end

  defp transport_send(%{transport: :ranch_tcp, socket: socket}, data) do
    :gen_tcp.send(socket, data)
  end

  defp transport_send(%{transport: :ranch_ssl, socket: socket}, data) do
    :ssl.send(socket, data)
  end

  defp transport_send(%{transport: transport, socket: socket}, data) do
    transport.send(socket, data)
  end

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
