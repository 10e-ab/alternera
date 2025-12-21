defmodule ReactiveProxy.Proxy.HttpProxyServer do
  @moduledoc """
  HTTP/HTTPS proxy server with SSL termination support using GenServer and :gen_tcp.
  """

  use GenServer
  require Logger
  alias ReactiveProxy.Proxy.CertificateError
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.WebSocketHandler
  alias ReactiveProxy.Proxy.WebSocketRecorder
  alias ReactiveProxy.Settings

  @default_port 8888
  @default_backlog 1024
  @default_max_connections 5000
  @default_accept_workers 10

  # Streaming threshold: only stream request bodies >= 64KB
  # Smaller bodies are buffered in memory to ensure redaction works
  # Larger bodies use streaming for memory efficiency (redaction limited for file-stored bodies)
  # Chunked encoding is always streamed regardless of size
  # Trade-off: Performance/stability prioritized over complete redaction for large payloads
  @streaming_threshold 64 * 1024

  # Helper to get timeout configuration
  defp get_timeout(key, default) do
    Application.get_env(:reactive_proxy, :timeouts, [])
    |> Keyword.get(key, default)
  end

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def get_status do
    GenServer.call(__MODULE__, :status)
  end

  # Server Implementation

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, @default_port)
    backlog = Keyword.get(opts, :backlog, @default_backlog)
    max_connections = Keyword.get(opts, :max_connections, @default_max_connections)
    accept_workers = Keyword.get(opts, :accept_workers, @default_accept_workers)

    case :gen_tcp.listen(port, [
           :binary,
           # Explicitly bind to all interfaces
           {:ip, {0, 0, 0, 0}},
           active: false,
           reuseaddr: true,
           packet: :http_bin,
           backlog: backlog,
           # Performance tuning
           # 256KB send buffer
           sndbuf: 256 * 1024,
           # 256KB receive buffer
           recbuf: 256 * 1024,
           # Disable Nagle's algorithm
           nodelay: true,
           # Enable TCP keepalive for client connections
           keepalive: true
         ]) do
      {:ok, listen_socket} ->
        Logger.info(
          "🚀 HTTP Proxy server listening on port #{port} (will accept connections shortly)"
        )

        Logger.info(
          "Configuration: backlog=#{backlog}, max_connections=#{max_connections}, workers=#{accept_workers}"
        )

        # Initialize connection tracking
        :ets.new(:proxy_connections, [:named_table, :public, :set, {:write_concurrency, true}])

        state = %{
          port: port,
          listen_socket: listen_socket,
          max_connections: max_connections,
          active_connections: 0,
          accept_workers: accept_workers
        }

        # Use handle_continue to defer accept worker spawn until after
        # all dependencies in the supervision tree have initialized.
        # This prevents race conditions where workers try to access
        # Repo, SettingsCache, or Endpoint before they're ready.
        {:ok, state, {:continue, :start_accepting}}

      {:error, reason} ->
        Logger.error("Failed to start proxy server: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:start_accepting, state) do
    Logger.info("✅ Dependencies ready, starting to accept proxy connections")

    # Start connection cleanup timer
    schedule_connection_cleanup()

    # NOW spawn accept workers - all dependencies in supervision tree are ready
    for i <- 1..state.accept_workers do
      spawn_link(fn ->
        Logger.info("Starting accept worker #{i}")
        accept_loop(state.listen_socket, state.max_connections, i)
      end)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, %{port: port} = state) do
    connection_count =
      case :ets.info(:proxy_connections, :size) do
        :undefined -> 0
        count -> count
      end

    {:reply,
     %{
       port: port,
       status: :running,
       active_connections: connection_count,
       max_connections: Map.get(state, :max_connections, @default_max_connections)
     }, state}
  end

  @impl true
  def handle_info(:cleanup_connections, state) do
    cleanup_stale_connections()
    schedule_connection_cleanup()
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # Clean up any connections associated with dead processes
    :ets.match_delete(:proxy_connections, {:_, pid, :_})
    {:noreply, state}
  end

  # Private Functions

  defp schedule_connection_cleanup do
    # Run cleanup every 30 seconds
    Process.send_after(self(), :cleanup_connections, 30_000)
  end

  defp cleanup_stale_connections do
    # Check if table exists
    case :ets.info(:proxy_connections, :size) do
      :undefined ->
        Logger.debug("Connection tracking table not initialized")

      _ ->
        now = :os.system_time(:second)
        # 5 minutes
        stale_threshold = now - 300

        # Fixed match specification - return as tuple correctly
        stale =
          :ets.select(:proxy_connections, [
            {
              {:"$1", :"$2", :"$3"},
              [{:<, :"$3", stale_threshold}],
              # Return as tuple
              [{{:"$1", :"$2"}}]
            }
          ])

        Enum.each(stale, fn {conn_id, pid} ->
          if Process.alive?(pid) do
            Logger.warning("Killing stale connection #{conn_id}")
            Process.exit(pid, :timeout)
          end

          :ets.delete(:proxy_connections, conn_id)
        end)

        if stale != [] do
          Logger.info("Cleaned up #{length(stale)} stale connections")
        end
    end
  end

  # Check if any LiveViews are actively listening (not paused)
  # UNUSED:   defp should_broadcast?() do
  # UNUSED:     case Registry.lookup(ReactiveProxy.LiveViewRegistry, "proxy_monitor") do
  # UNUSED:       [] ->
  # UNUSED:         false
  # UNUSED:
  # UNUSED:       listeners ->
  # UNUSED:         Enum.any?(listeners, fn {_pid, %{paused: paused}} -> !paused end)
  # UNUSED:     end
  # UNUSED:   end

  defp accept_loop(listen_socket, max_connections, worker_id) do
    # Check connection limit before accepting
    connection_count = :ets.info(:proxy_connections, :size)

    if connection_count >= max_connections do
      Logger.warning(
        "[Worker #{worker_id}] Connection limit reached (#{connection_count}/#{max_connections}), throttling..."
      )

      # Backoff when at capacity
      Process.sleep(100)
      accept_loop(listen_socket, max_connections, worker_id)
    else
      case :gen_tcp.accept(listen_socket) do
        {:ok, client_socket} ->
          # Track the connection
          connection_id = :erlang.unique_integer([:positive])

          # Log immediately upon accept
          Logger.info(
            "[Worker #{worker_id}] TCP connection accepted! Connection ID: #{connection_id}"
          )

          # Handle connection in separate process with proper socket ownership transfer
          handler_pid =
            spawn(fn ->
              # Register this connection
              :ets.insert(:proxy_connections, {connection_id, self(), :os.system_time(:second)})

              Logger.info(
                "[Worker #{worker_id}] Handler process started for connection #{connection_id}"
              )

              try do
                handle_connection(client_socket, connection_id)
              rescue
                e ->
                  Logger.error("[Worker #{worker_id}] Handler crashed: #{inspect(e)}")
                  Logger.error(Exception.format_stacktrace())
                  reraise e, __STACKTRACE__
              after
                # Always cleanup on exit
                :ets.delete(:proxy_connections, connection_id)
                :gen_tcp.close(client_socket)
              end
            end)

          # CRITICAL: Transfer socket ownership to the handler process
          case :gen_tcp.controlling_process(client_socket, handler_pid) do
            :ok ->
              # Monitor the handler process to cleanup if it crashes
              Process.monitor(handler_pid)

              Logger.debug(
                "[Worker #{worker_id}] Connection #{connection_id} accepted (total: #{connection_count + 1})"
              )

            {:error, reason} ->
              Logger.error(
                "[Worker #{worker_id}] Failed to transfer socket ownership: #{inspect(reason)}"
              )

              :gen_tcp.close(client_socket)
              :ets.delete(:proxy_connections, connection_id)
          end

          accept_loop(listen_socket, max_connections, worker_id)

        {:error, :closed} ->
          Logger.info("[Worker #{worker_id}] Listen socket closed")

        {:error, :emfile} ->
          # Too many open files
          Logger.error("[Worker #{worker_id}] Too many open files, backing off...")
          Process.sleep(1000)
          accept_loop(listen_socket, max_connections, worker_id)

        {:error, reason} ->
          Logger.error("[Worker #{worker_id}] Accept error: #{inspect(reason)}")
          Process.sleep(100)
          accept_loop(listen_socket, max_connections, worker_id)
      end
    end
  end

  defp handle_connection(socket, connection_id) do
    # Reset socket options after accept to ensure clean state
    # The listen socket has packet: :http_bin, but we need to reset it
    case :inet.setopts(socket, [{:packet, :raw}, {:active, false}, {:mode, :binary}]) do
      :ok ->
        # Check if PROXY protocol is enabled via configuration
        real_client_ip =
          if Application.get_env(:reactive_proxy, :proxy_protocol_enabled, false) do
            case read_proxy_protocol_header(socket) do
              {:ok, client_ip} ->
                Logger.info(
                  "[Conn #{connection_id}] PROXY protocol: Real client IP is #{client_ip}"
                )

                client_ip

              {:error, reason} ->
                Logger.warning(
                  "[Conn #{connection_id}] PROXY protocol error: #{inspect(reason)}, using socket IP"
                )

                # Fall back to socket IP
                get_client_ip(socket)
            end
          else
            # PROXY protocol not enabled, use socket IP directly
            get_client_ip(socket)
          end

        # Detect the protocol being used by the client
        case ReactiveProxy.Proxy.ConnectionProtocolDetector.detect_protocol(socket, connection_id) do
          {:ok, :http2_cleartext, initial_data} ->
            handle_http2_connection(socket, initial_data, connection_id, real_client_ip)

          {:ok, :tls, _initial_data} ->
            # TLS connection - could be HTTPS with ALPN for HTTP/2
            # For now, we don't support direct TLS connections
            Logger.warning("[Conn #{connection_id}] Direct TLS connections not yet supported")

            send_to_socket(
              socket,
              "HTTP/1.1 400 Bad Request\r\n\r\nDirect TLS connections not supported. Use HTTP CONNECT method.\r\n"
            )

            close_socket(socket)

          {:ok, :http1, initial_data} ->
            # Regular HTTP/1.1 connection
            handle_http1_connection(socket, initial_data, connection_id, real_client_ip)

          {:error, reason} ->
            Logger.error("[Conn #{connection_id}] Protocol detection failed: #{inspect(reason)}")
            :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.error("[Conn #{connection_id}] Failed to set socket options: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp handle_http2_connection(socket, initial_data, connection_id, client_ip) do
    Logger.info("[Conn #{connection_id}] HTTP/2 cleartext connection detected")

    # Validate the HTTP/2 preface
    case ReactiveProxy.Proxy.ConnectionProtocolDetector.validate_http2_preface(
           socket,
           initial_data
         ) do
      {:ok, remaining_data} ->
        # Hand off to HTTP/2 handler
        # Note: Authentication and tenant preference checking happens in Http2Handler
        # after we receive the first HEADERS frame with authentication credentials
        user_id = nil
        auth_info = %{}

        ReactiveProxy.Proxy.Http2Handler.handle_connection(
          socket,
          remaining_data,
          connection_id,
          client_ip,
          user_id,
          auth_info
        )

      {:error, reason} ->
        Logger.error("[Conn #{connection_id}] Invalid HTTP/2 preface: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp handle_http1_connection(socket, initial_data, connection_id, real_client_ip) do
    # Continue with existing HTTP/1.1 logic
    # We need to handle the initial_data that was already read

    # First, set to http_bin for HTTP parsing
    # Increase packet size limit for long URIs (WebSocket requests with many query params)
    :ok = :inet.setopts(socket, [{:packet, :http_bin}, {:packet_size, 65_536}, {:active, false}])

    Logger.debug("[Conn #{connection_id}] New HTTP/1.1 connection from #{real_client_ip}")

    # Set socket timeouts
    connection_timeout = get_timeout(:connection_idle, 600_000)
    :inet.setopts(socket, [{:send_timeout, connection_timeout}])

    # Parse the initial data as an HTTP/1.1 request
    case parse_request_from_data(initial_data, socket, connection_id, real_client_ip) do
      {:ok, request_data} ->
        # Add client_protocol to request data
        request_data_with_protocol = Map.put(request_data, :client_protocol, "HTTP/1.1")

        Logger.debug(
          "[Conn #{connection_id}] Parsed request: #{inspect(request_data_with_protocol, pretty: true)}"
        )

        process_request(socket, request_data_with_protocol, connection_id)

      {:error, :timeout} ->
        Logger.warning(
          "[Conn #{connection_id}] Initial request timeout (#{get_timeout(:initial_request, 30_000)}ms)"
        )

        send_error_response(
          socket,
          408,
          "Request Timeout - Client took too long to send initial request"
        )

        :gen_tcp.close(socket)

      {:error, :etimedout} ->
        # Handle timeout from recv operations
        Logger.warning("[Conn #{connection_id}] Request body timeout")

        send_error_response(
          socket,
          408,
          "Request Timeout - Client took too long to send request body"
        )

        :gen_tcp.close(socket)

      {:error, reason} ->
        Logger.error("[Conn #{connection_id}] Failed to parse request: #{inspect(reason)}")
        send_error_response(socket, 400, "Bad Request")
        :gen_tcp.close(socket)
    end
  end

  # Unused functions - kept for potential future use
  # defp parse_request(socket, connection_id) do
  #   parse_request_with_client_ip(socket, connection_id, get_client_ip(socket))
  # end

  # defp parse_request_with_client_ip(socket, connection_id, client_ip) do
  #   with {:ok, request_line} <- read_request_line(socket, connection_id),
  #        {:ok, headers} <- read_headers(socket, connection_id) do
  #     {method, uri, version} = parse_request_line(request_line)
  #     {:ok, body} = read_body(socket, headers, method)
  #
  #     request_data = %{
  #       method: method,
  #       uri: uri,
  #       version: version,
  #       headers: headers,
  #       body: body,
  #       client_ip: client_ip,
  #       # Default to HTTP/1.1 for non-detected connections
  #       client_protocol: "HTTP/1.1"
  #     }
  #
  #     {:ok, request_data}
  #   else
  #     {:error, reason} -> {:error, reason}
  #   end
  # end

  # Parse request from already-read data (after protocol detection)
  defp parse_request_from_data(initial_data, socket, connection_id, client_ip) do
    # Parse the initial data as HTTP/1.1
    # We need to simulate feeding this data to the HTTP parser
    # Since Erlang's packet parsing works on socket reads, we'll need to
    # parse manually or use a different approach

    # If initial_data is empty, read from socket in :http_bin packet mode
    if byte_size(initial_data) == 0 do
      Logger.debug("[Conn #{connection_id}] Initial data empty, reading HTTP request from socket")
      read_http_request_from_socket(socket, connection_id, client_ip)
    else
      # For now, let's try to parse the request line from the data
      case parse_http_request_from_binary(initial_data) do
        {:ok, method, uri, version, remaining} ->
          # Now read headers from socket (they might be in remaining data)
          with {:ok, headers} <- read_headers_with_buffer(socket, remaining, connection_id),
               # NOTE: tenant_id and request_host are nil at this parsing stage
               # Domain filtering will only work for HTTPS requests with full context
               {:ok, body} <- read_body(socket, headers, method, nil, nil) do
            request_data = %{
              method: method,
              uri: uri,
              version: version,
              headers: headers,
              body: body,
              client_ip: client_ip
            }

            {:ok, request_data}
          else
            {:error, reason} ->
              Logger.debug("[Conn #{connection_id}] Failed to read request: #{inspect(reason)}")
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Read HTTP request from socket when in :http_bin packet mode
  defp read_http_request_from_socket(socket, connection_id, client_ip) do
    timeout = get_timeout(:initial_request, 30_000)

    # Increase packet size limit for long URIs (WebSocket requests with many query params)
    :inet.setopts(socket, [{:packet_size, 65_536}])

    # Handle both atom and string methods (keep-alive requests may return strings)
    with {:ok, {:http_request, method, uri, version}} <-
           :gen_tcp.recv(socket, 0, timeout),
         {:ok, headers} <- read_headers(socket, connection_id),
         method_str = if(is_atom(method), do: Atom.to_string(method), else: method),
         # NOTE: tenant_id and request_host are nil at this parsing stage
         # Domain filtering will only work for HTTPS requests with full context
         {:ok, body} <- read_body(socket, headers, method_str, nil, nil) do
      request_data = %{
        method: method_str,
        uri: uri,
        version: version,
        headers: headers,
        body: body,
        client_ip: client_ip
      }

      {:ok, request_data}
    else
      {:error, reason} ->
        Logger.debug(
          "[Conn #{connection_id}] Failed to read HTTP request from socket: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # Parse HTTP request line from binary data
  defp parse_http_request_from_binary(data) do
    case String.split(data, "\r\n", parts: 2) do
      [request_line, rest] ->
        case String.split(request_line, " ", parts: 3) do
          [method, uri_str, version] ->
            # Parse the URI
            uri = parse_uri_string(uri_str)
            {:ok, method, uri, version, rest}

          _ ->
            Logger.debug(
              "Invalid request line, got #{length(String.split(request_line, " "))} parts: #{inspect(request_line)}"
            )

            {:error, :invalid_request_line}
        end

      _ ->
        Logger.debug(
          "Incomplete request - data size: #{byte_size(data)} bytes, data: #{inspect(String.slice(data, 0, 100))}"
        )

        {:error, :incomplete_request}
    end
  end

  # Parse URI string into the format expected by the rest of the code
  defp parse_uri_string(uri_str) do
    # This should match the format returned by :http_request parsing
    # For simplicity, returning as string for now
    uri_str
  end

  # Read headers with a buffer of already-read data
  defp read_headers_with_buffer(socket, buffer, connection_id) do
    # Try to parse headers from buffer first
    case parse_headers_from_buffer(buffer) do
      {:ok, headers, _remaining_buffer} ->
        # Put remaining data back somehow or handle it
        # For now, we'll assume headers end in buffer
        {:ok, headers}

      {:need_more_data, _partial_headers} ->
        # Need to read more from socket
        read_remaining_headers(socket, connection_id)
    end
  end

  defp parse_headers_from_buffer(buffer) do
    case String.split(buffer, "\r\n\r\n", parts: 2) do
      [headers_str, rest] ->
        headers = parse_header_lines(String.split(headers_str, "\r\n"))
        {:ok, headers, rest}

      _ ->
        {:need_more_data, buffer}
    end
  end

  defp parse_header_lines(lines) do
    Enum.map(lines, fn line ->
      case String.split(line, ": ", parts: 2) do
        [key, value] -> {key, value}
        _ -> nil
      end
    end)
    |> Enum.filter(&(&1 != nil))
  end

  defp read_remaining_headers(socket, connection_id) do
    # Set socket to header reading mode and continue
    # Increase packet size limit for long header values (cookies, auth tokens, etc.)
    :inet.setopts(socket, [{:packet, :httph_bin}, {:packet_size, 65_536}])
    read_headers(socket, connection_id)
  end

  # Unused function - kept for potential future use
  # defp read_request_line(socket, connection_id) do
  #   initial_timeout = get_timeout(:initial_request, 30_000)
  #
  #   case :gen_tcp.recv(socket, 0, initial_timeout) do
  #     {:ok, {:http_request, _method, _uri, _version}} = result ->
  #       # Set socket to read headers
  #       :inet.setopts(socket, packet: :httph_bin)
  #       result
  #
  #     {:error, :timeout} ->
  #       Logger.warning(
  #         "[Conn #{connection_id}] Request line timeout (#{get_timeout(:initial_request, 30_000)}ms)"
  #       )
  #
  #       {:error, :timeout}
  #
  #     error ->
  #       error
  #   end
  # end

  defp read_headers(socket, connection_id) do
    read_headers_acc(socket, %{}, connection_id)
  end

  defp read_headers_acc(socket, headers, connection_id) do
    headers_timeout = get_timeout(:request_headers, 10_000)

    case :gen_tcp.recv(socket, 0, headers_timeout) do
      {:ok, {:http_header, _, field, _, value}} ->
        field_str =
          case field do
            atom when is_atom(atom) -> Atom.to_string(atom)
            binary when is_binary(binary) -> binary
            other -> to_string(other)
          end

        value_str = to_string(value)
        read_headers_acc(socket, Map.put(headers, field_str, value_str), connection_id)

      {:ok, :http_eoh} ->
        {:ok, headers}

      {:ok, {:http_error, data}} ->
        # This can happen if the client sends malformed headers or
        # if we're trying to read HTTP headers from a PROXY protocol stream
        Logger.warning("[Conn #{connection_id}] HTTP parsing error: #{inspect(data)}")
        {:error, {:http_error, data}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_body(socket, headers, method, tenant_id, request_host) do
    # Methods that typically don't have a body
    no_body_methods = ["GET", "HEAD", "DELETE", "OPTIONS"]

    # Check if client expects 100-continue
    expects_continue =
      Enum.any?(headers, fn {key, value} ->
        String.downcase(key) == "expect" && String.downcase(value) == "100-continue"
      end)

    # Send 100 Continue if client expects it
    if expects_continue do
      Logger.info("Client sent Expect: 100-continue, sending 100 Continue response")
      send_to_socket(socket, "HTTP/1.1 100 Continue\r\n\r\n")
    end

    # Check for chunked transfer encoding
    transfer_encoding =
      Enum.find_value(headers, fn {key, value} ->
        if String.downcase(key) == "transfer-encoding" do
          String.downcase(value)
        end
      end)

    content_length = get_content_length(headers)

    # If Transfer-Encoding: chunked is present, use streaming
    if transfer_encoding == "chunked" do
      # For methods that typically don't have a body, don't try to read chunked body
      # This handles the case where clients send Transfer-Encoding header without body
      if String.upcase(to_string(method)) in Enum.map(no_body_methods, &String.upcase/1) do
        Logger.info("Ignoring Transfer-Encoding: chunked for #{method} request")
        {:ok, ""}
      else
        Logger.info("Client using chunked transfer encoding, enabling streaming with capture")
        # Start collector for chunked data (no content length known)
        start_streaming_with_collector(socket, :chunked, headers, tenant_id, request_host)
      end
    else
      # Regular content-length based reading
      if is_integer(content_length) and content_length > 0 do
        if content_length >= @streaming_threshold do
          # Stream large bodies (>= 64KB) with capture
          Logger.info(
            "Large request body detected (#{content_length} bytes), using streaming with capture"
          )

          start_streaming_with_collector(
            socket,
            content_length,
            headers,
            tenant_id,
            request_host
          )
        else
          # Buffer small bodies (< 64KB) in memory
          :inet.setopts(socket, [{:packet, :raw}])
          body_timeout = get_timeout(:request_body, 60_000)
          :gen_tcp.recv(socket, content_length, body_timeout)
        end
      else
        {:ok, ""}
      end
    end
  end

  # Start streaming with StreamingBodyCollector for body capture
  defp start_streaming_with_collector(socket, size_or_chunked, headers, tenant_id, request_host) do
    Logger.warning(
      "🔴 [BODY CAPTURE] Starting streaming with body capture - size: #{inspect(size_or_chunked)}"
    )

    Logger.info(
      "[STREAMING] Starting streaming with body capture - size: #{inspect(size_or_chunked)}"
    )

    # Generate unique record ID for this collection
    record_id = Ecto.UUID.generate()

    # Get content type from headers
    content_type = get_content_type(headers)

    # Get tenant's large payload domain configuration
    save_large_payload_domains = get_tenant_large_payload_domains(tenant_id)

    # Start collector with domain filtering configuration
    collector_opts = [
      content_type: content_type,
      tenant_id: tenant_id,
      request_host: request_host,
      save_large_payload_domains: save_large_payload_domains
    ]

    collector_opts =
      case size_or_chunked do
        size when is_integer(size) ->
          Keyword.put(collector_opts, :content_length, size)

        _ ->
          collector_opts
      end

    collector = ReactiveProxy.StreamingBodyCollector.start_collection(record_id, collector_opts)
    Logger.debug("[STREAMING] Body collector started with domain filtering")

    # Create Agent to hold storage result after streaming completes
    {:ok, result_pid} = Agent.start_link(fn -> nil end)
    Logger.debug("[STREAMING] Result Agent started")

    # Return streaming marker with collector and result holder
    # The generator function will be created later by create_body_stream_function()
    # when the body is actually needed for the upstream request
    {:ok, {:stream, size_or_chunked, socket, collector, result_pid}}
  end

  defp get_content_type(headers) do
    Enum.find_value(headers, "application/octet-stream", fn {key, value} ->
      if String.downcase(key) == "content-type" do
        value
      end
    end)
  end

  defp get_content_length(headers) do
    Enum.find_value(headers, nil, fn {key, value} ->
      if String.downcase(key) == "content-length" do
        case Integer.parse(to_string(value)) do
          {length, _} -> length
          :error -> nil
        end
      end
    end)
  end

  # Fetch tenant's large payload domain configuration
  defp get_tenant_large_payload_domains(nil), do: []

  defp get_tenant_large_payload_domains(tenant_id) do
    ReactiveProxy.Settings.get_save_large_payload_to_file_domains(tenant_id)
  end

  # Convert streaming body marker to storage result for recording
  # Format: {:stream, size, socket, collector, result_pid} - streaming with capture
  # Returns {body_or_storage_result, original_size} tuple
  # PUBLIC: Called from HttpExchangeRecorder after streaming completes
  def prepare_body_for_recording({:stream, size_or_chunked, _socket, _collector, result_pid}) do
    Logger.warning(
      "🟢 [BODY CAPTURE] Retrieving body capture result from Agent - size: #{inspect(size_or_chunked)}"
    )

    # Retrieve storage result from Agent (set by streaming generator at EOF)
    storage_result =
      try do
        result = Agent.get(result_pid, & &1)
        Logger.warning("🟢 [BODY CAPTURE] Retrieved result from Agent: #{inspect(result)}")
        result
      rescue
        error ->
          Logger.error("Failed to retrieve streaming body result from Agent: #{inspect(error)}")
          nil
      end

    # Clean up Agent if still alive
    try do
      Agent.stop(result_pid)
    rescue
      _ -> :ok
    end

    case storage_result do
      nil ->
        # Streaming failed or was aborted - this should not happen
        Logger.error(
          "Body capture failed for streaming upload (size: #{inspect(size_or_chunked)})"
        )

        size = if is_integer(size_or_chunked), do: size_or_chunked, else: 0
        # Return empty body with error logged
        {"", size}

      %{} = result ->
        # Successfully captured body content
        {result, Map.get(result, :size, 0)}
    end
  end

  def prepare_body_for_recording(body), do: {body, nil}

  # Create a streaming function for reading body from socket with body capture
  # Returns a generator function that Mint can call repeatedly to get chunks
  # Format: {:stream, size, socket, collector, result_pid} - with capture
  defp create_body_stream_function(socket, size_or_chunked, collector, result_pid) do
    # Tee streaming with body capture
    case size_or_chunked do
      :chunked ->
        create_tee_chunked_stream(socket, collector, result_pid)

      content_length when is_integer(content_length) ->
        chunk_size = 64 * 1024
        create_tee_fixed_stream(socket, content_length, 0, chunk_size, collector, result_pid)
    end
  end

  # Create streaming function for chunked transfer encoding
  defp create_chunked_stream_function(socket) do
    fn ->
      is_ssl = ssl_socket?(socket)
      set_packet_mode(socket, :line, is_ssl)

      case socket_recv(socket, 0, 30_000, is_ssl) do
        {:ok, size_line} ->
          # Parse chunk size (hex number)
          size_str = String.trim(size_line)

          case Integer.parse(size_str, 16) do
            {0, _} ->
              # Last chunk (size 0), read trailing CRLF and signal EOF
              socket_recv(socket, 2, 1000, is_ssl)
              :eof

            {size, _} when size > 0 ->
              # Read chunk data
              set_packet_mode(socket, :raw, is_ssl)

              case socket_recv(socket, size, 30_000, is_ssl) do
                {:ok, chunk} ->
                  # Read trailing CRLF
                  socket_recv(socket, 2, 1000, is_ssl)
                  # Switch back to line mode for next chunk
                  set_packet_mode(socket, :line, is_ssl)
                  # Return chunk and next function
                  {:ok, chunk, create_chunked_stream_function(socket)}

                {:error, reason} ->
                  {:error, reason}
              end

            _ ->
              {:error, :invalid_chunk_size}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Create streaming function for fixed content-length
  defp create_fixed_size_stream_function(socket, remaining, chunk_size) do
    fn ->
      if remaining <= 0 do
        :eof
      else
        is_ssl = ssl_socket?(socket)
        set_packet_mode(socket, :raw, is_ssl)

        # Read up to chunk_size or remaining bytes, whichever is smaller
        to_read = min(remaining, chunk_size)

        case socket_recv(socket, to_read, 30_000, is_ssl) do
          {:ok, chunk} ->
            new_remaining = remaining - byte_size(chunk)
            {:ok, chunk, create_fixed_size_stream_function(socket, new_remaining, chunk_size)}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  # ==============================================================================
  # STREAMING CLEANUP HELPER
  # ==============================================================================

  # Helper: Finalize collector and store partial result when size limit reached
  # This is used when we stop collecting but want to save what we've collected so far
  # NOTE: We don't stop the Agent here - it will be stopped by prepare_body_for_recording
  # after the recording Task retrieves the result
  defp finalize_and_store_partial(collector, result_pid) do
    Logger.debug(
      "Finalizing partial body collection: mode=#{collector.storage_mode}, size=#{collector.current_size}"
    )

    case ReactiveProxy.StreamingBodyCollector.finalize(collector) do
      {:ok, result} ->
        Logger.warning(
          "[FINALIZE PARTIAL] 🟢 Successfully finalized partial body: #{result.size} bytes, storage_type=#{result.storage_type}, content_type=#{result.content_type}, is_truncated=#{result.is_truncated}"
        )

        Agent.update(result_pid, fn _ -> result end)
        Logger.warning("[FINALIZE PARTIAL] 🟢 Stored result in Agent #{inspect(result_pid)}")

      {:error, reason} ->
        Logger.error(
          "[FINALIZE PARTIAL] ❌ Failed to finalize partial collector: #{inspect(reason)}, collector was in storage_mode=#{collector.storage_mode} with #{collector.current_size} bytes"
        )

        Agent.update(result_pid, fn _ -> nil end)

        Logger.error(
          "[FINALIZE PARTIAL] ❌ Stored nil in Agent #{inspect(result_pid)} due to error"
        )
    end

    # Don't stop Agent - let prepare_body_for_recording handle it
    :ok
  end

  # Helper: Clean up streaming resources on error or stop
  # Cancels the collector (if not already cancelled) and stops the Agent process
  defp cleanup_streaming_resources(collector, result_pid, cancel_collector \\ true) do
    if cancel_collector do
      ReactiveProxy.StreamingBodyCollector.cancel(collector)
    end

    Agent.update(result_pid, fn _ -> nil end)
    Agent.stop(result_pid)
    :ok
  end

  # ==============================================================================
  # TEE STREAM FUNCTIONS - Stream to both upstream AND body collector
  # ==============================================================================

  # Tee stream for chunked encoding - reads chunks and writes to both collector and upstream
  defp create_tee_chunked_stream(socket, collector, result_pid) do
    fn ->
      is_ssl = ssl_socket?(socket)
      set_packet_mode(socket, :line, is_ssl)

      case socket_recv(socket, 0, 30_000, is_ssl) do
        {:ok, size_line} ->
          # Parse chunk size (hex number)
          size_str = String.trim(size_line)

          case Integer.parse(size_str, 16) do
            {0, _} ->
              # Last chunk (size 0), finalize collection
              socket_recv(socket, 2, 1000, is_ssl)
              finalize_and_store(collector, result_pid)
              :eof

            {size, _} when size > 0 ->
              # Read chunk data
              set_packet_mode(socket, :raw, is_ssl)

              case socket_recv(socket, size, 30_000, is_ssl) do
                {:ok, chunk} ->
                  # Read trailing CRLF
                  socket_recv(socket, 2, 1000, is_ssl)

                  # TEE: Write to collector
                  case tee_to_collector(collector, chunk) do
                    {:ok, updated_collector} ->
                      # Return chunk for upstream + continue with updated collector
                      next_fn = create_tee_chunked_stream(socket, updated_collector, result_pid)
                      {:ok, chunk, next_fn}

                    {:stop_collecting, reason, updated_collector} ->
                      # Collection stopped (size limit reached), finalize partial and switch to pure streaming
                      Logger.warning(
                        "Body collection stopped (#{inspect(reason)}), saving partial (#{updated_collector.current_size} bytes collected) and continuing with pure streaming"
                      )

                      finalize_and_store_partial(updated_collector, result_pid)
                      next_fn = create_chunked_stream_function(socket)
                      {:ok, chunk, next_fn}
                  end

                {:error, reason} ->
                  cleanup_streaming_resources(collector, result_pid)
                  {:error, reason}
              end

            _ ->
              cleanup_streaming_resources(collector, result_pid)
              {:error, :invalid_chunk_size}
          end

        {:error, reason} ->
          cleanup_streaming_resources(collector, result_pid)
          {:error, reason}
      end
    end
  end

  # Tee stream for fixed content-length - reads in chunks and writes to both collector and upstream
  defp create_tee_fixed_stream(socket, total_size, bytes_read, chunk_size, collector, result_pid) do
    fn ->
      Logger.debug("[TEE] Generator called - bytes_read: #{bytes_read}/#{total_size}")

      if bytes_read >= total_size do
        # All bytes read, finalize collection
        Logger.debug("[TEE] All bytes read, finalizing collection")
        finalize_and_store(collector, result_pid)
        :eof
      else
        is_ssl = ssl_socket?(socket)
        set_packet_mode(socket, :raw, is_ssl)

        # Read up to chunk_size or remaining bytes
        to_read = min(total_size - bytes_read, chunk_size)

        Logger.debug(
          "[TEE] Reading #{to_read} bytes from client socket (#{bytes_read}/#{total_size})"
        )

        case socket_recv(socket, to_read, 30_000, is_ssl) do
          {:ok, chunk} ->
            chunk_size_actual = byte_size(chunk)
            new_bytes_read = bytes_read + chunk_size_actual

            Logger.debug(
              "[TEE] Read #{chunk_size_actual} bytes, total: #{new_bytes_read}/#{total_size}"
            )

            # TEE: Write to collector
            case tee_to_collector(collector, chunk) do
              {:ok, updated_collector} ->
                Logger.debug("[TEE] Chunk written to collector, returning for upstream")
                # Return chunk for upstream + continue
                next_fn =
                  create_tee_fixed_stream(
                    socket,
                    total_size,
                    new_bytes_read,
                    chunk_size,
                    updated_collector,
                    result_pid
                  )

                {:ok, chunk, next_fn}

              {:stop_collecting, reason, updated_collector} ->
                # Collection stopped (size limit reached), finalize partial and switch to pure streaming
                Logger.warning(
                  "[TEE] Body collection stopped at #{new_bytes_read} bytes: #{inspect(reason)}, saving partial (#{updated_collector.current_size} bytes collected) and switching to pure streaming"
                )

                finalize_and_store_partial(updated_collector, result_pid)

                next_fn =
                  create_fixed_size_stream_function(
                    socket,
                    total_size - new_bytes_read,
                    chunk_size
                  )

                {:ok, chunk, next_fn}
            end

          {:error, reason} ->
            Logger.error("[TEE] Failed to read from client socket: #{inspect(reason)}")
            cleanup_streaming_resources(collector, result_pid)
            {:error, reason}
        end
      end
    end
  end

  # Helper: Tee chunk to collector with error handling
  # Returns {:ok, updated_collector} or {:stop_collecting, reason, collector_with_partial_data}
  defp tee_to_collector(collector, chunk) do
    case ReactiveProxy.StreamingBodyCollector.add_chunk(collector, chunk) do
      {:ok, updated} ->
        {:ok, updated}

      {:stop_collecting, reason, updated_collector} ->
        # Collector decided to stop (e.g., size limit reached)
        # Returns the collector with all data collected up to the stopping point
        # DON'T cancel - the collector contains captured data that finalize_and_store_partial will save
        {:stop_collecting, reason, updated_collector}

      {:error, reason} ->
        Logger.error("Body collection error: #{inspect(reason)}, continuing proxy")
        ReactiveProxy.StreamingBodyCollector.cancel(collector)
        {:stop_collecting, reason, collector}
    end
  end

  # Helper: Finalize collector and store result in Agent
  defp finalize_and_store(collector, result_pid) do
    case ReactiveProxy.StreamingBodyCollector.finalize(collector) do
      {:ok, storage_result} ->
        Logger.debug(
          "Body collection completed: #{storage_result.storage_type}, size: #{storage_result.size}"
        )

        Agent.update(result_pid, fn _ -> storage_result end)

      {:error, reason} ->
        Logger.error("Failed to finalize body collection: #{inspect(reason)}")
        Agent.update(result_pid, fn _ -> nil end)
    end
  end

  # Helper to check if socket is SSL
  # SSL socket tuple can have different formats:
  # - 3 elements: {:sslsocket, gen_tcp_info, pids}
  # - 8 elements: {:sslsocket, port, pid, pid, atom, atom, ref, list}
  defp ssl_socket?({:sslsocket, _, _}), do: true
  defp ssl_socket?({:sslsocket, _, _, _, _, _, _, _}), do: true
  defp ssl_socket?(_), do: false

  # Helper to set packet mode for both TCP and SSL sockets
  defp set_packet_mode(socket, mode, true = _is_ssl), do: :ssl.setopts(socket, [{:packet, mode}])

  defp set_packet_mode(socket, mode, false = _is_ssl),
    do: :inet.setopts(socket, [{:packet, mode}])

  # Helper to recv from both TCP and SSL sockets
  defp socket_recv(socket, length, timeout, true = _is_ssl),
    do: :ssl.recv(socket, length, timeout)

  defp socket_recv(socket, length, timeout, false = _is_ssl),
    do: :gen_tcp.recv(socket, length, timeout)

  # Unused function - kept for potential future use
  # defp parse_request_line({:http_request, method, uri, version}) do
  #   {to_string(method), uri, version}
  # end

  defp process_request(socket, request_data, connection_id) do
    # Check authentication (pass client IP for IP-based auth)
    Logger.info(
      "[Conn #{connection_id}] Client IP: #{request_data.client_ip}, checking authentication..."
    )

    case ReactiveProxy.Proxy.Authenticator.authenticate(
           request_data.headers,
           request_data.client_ip
         ) do
      {:ok, user_id, auth_info} ->
        auth_method = Map.get(auth_info, :method, "unknown")
        auth_ip = Map.get(auth_info, :ip) || request_data.client_ip

        Logger.info(
          "[Conn #{connection_id}] ✓ Authenticated - Method: #{auth_method}, IP: #{auth_ip}"
        )

        # Add user_id and auth_info to request_data for downstream processing
        request_data_with_user =
          request_data
          |> Map.put(:user_id, user_id)
          |> Map.put(:auth_info, auth_info)

        case request_data.method do
          "CONNECT" ->
            handle_connect_request(socket, request_data_with_user)

          _ ->
            handle_http_request(socket, request_data_with_user)
        end

      {:error, reason} ->
        Logger.warning(
          "[Conn #{connection_id}] Authentication failed for IP #{request_data.client_ip}: #{inspect(reason)}"
        )

        Logger.warning(
          "[Conn #{connection_id}] Headers provided: #{inspect(Map.keys(request_data.headers))}"
        )

        # Record authentication failure (tenant_id will be nil since auth failed)
        # This is important for security auditing and debugging auth issues
        url = build_url(request_data)

        # Create minimal auth_info for unauthenticated requests
        auth_info = %{
          ip: request_data.client_ip,
          method: "none",
          tenant_id: nil
        }

        # Always record authentication failures for security auditing
        # We don't check should_record_exchange since this is a security event
        prepared_request =
          HttpExchangeRecorder.broadcast_request(
            request_data,
            url,
            nil,
            # user_id
            auth_info,
            nil
          )

        error_reason = "Authentication failed: #{inspect(reason)}"

        HttpExchangeRecorder.record_failed_exchange_async(
          prepared_request,
          error_reason,
          0,
          407,
          "Proxy Authentication Required",
          "text/plain"
        )

        # Send 407 Proxy Authentication Required
        response = ReactiveProxy.Proxy.Authenticator.build_auth_required_response()
        send_to_socket(socket, response)
        close_socket(socket)
    end
  end

  defp handle_connect_request(socket, request_data) do
    request_start_time = System.monotonic_time(:millisecond)

    # Log the entire CONNECT request
    Logger.info("[CONNECT] Received CONNECT request:")
    Logger.info("[CONNECT]   Method: #{request_data.method}")
    Logger.info("[CONNECT]   URI: #{inspect(request_data.uri)}")
    Logger.info("[CONNECT]   Client IP: #{request_data.client_ip}")
    Logger.info("[CONNECT]   Headers: #{inspect(request_data.headers)}")

    # Extract user_id and auth_info if present
    user_id = Map.get(request_data, :user_id)
    auth_info = Map.get(request_data, :auth_info, %{})

    Logger.info("[CONNECT]   User ID: #{inspect(user_id)}")
    Logger.info("[CONNECT]   Auth Info: #{inspect(auth_info)}")

    {host, port} =
      case request_data.uri do
        # Handle tuple format like {:scheme, host, port}
        {_scheme, host, port} when is_integer(port) ->
          {host, port}

        {_scheme, host, port} when is_binary(port) ->
          {host, String.to_integer(port)}

        # Handle string format like "host:port"
        host_port when is_binary(host_port) ->
          case String.split(host_port, ":") do
            [host, port_str] ->
              {host, String.to_integer(port_str)}

            [host] ->
              # Default to port 443 for HTTPS if no port specified
              {host, 443}

            _ ->
              Logger.error("Invalid host:port format: #{host_port}")
              {host_port, 443}
          end

        # Handle other formats
        other ->
          host_port_str = to_string(other)

          case String.split(host_port_str, ":") do
            [host, port_str] ->
              {host, String.to_integer(port_str)}

            [host] ->
              # Default to port 443 for HTTPS if no port specified
              {host, 443}

            _ ->
              Logger.error("Invalid host:port format: #{host_port_str}")
              {host_port_str, 443}
          end
      end

    Logger.info("[CONNECT] Parsed target: #{host}:#{port}")

    tenant_id = Map.get(auth_info, :tenant_id)

    # Check for test header in CONNECT request
    case ReactiveProxy.Testing.TestMatcher.check_test_header(request_data.headers) do
      {:test_id, test_id} ->
        Logger.info("[CONNECT] 🎭 TEST CONNECT detected for test ID: #{test_id}")

        handle_mocked_connect(
          socket,
          request_data,
          host,
          port,
          test_id,
          request_start_time,
          user_id,
          auth_info
        )

      :no_header ->
        # Conditional interception based on routing rules and recording mode
        # Only intercept (SSL termination) if:
        # 1. Host is NOT in ignore list (should be recorded), OR
        # 2. Routing rules MIGHT exist (compiled mode is active or rules exist in DB)
        should_intercept =
          if tenant_id do
            # Check if host should be recorded
            should_record = not should_ignore_host?(host, tenant_id)

            # Check if routing rules might exist for this tenant
            # IMPORTANT: If compiled rules are active, we can't know which hosts they handle
            # without evaluating them, so we must intercept to be safe
            has_possible_rules =
              case ReactiveProxy.RoutingRules.RuleEvaluator.get_evaluation_mode(tenant_id) do
                {:compiled, _module, _version} ->
                  # Compiled rules active - must intercept to check if they match
                  true

                :interpreted ->
                  # Interpreted mode - check if any rules exist for this host
                  ReactiveProxy.RoutingRules.has_rules?(tenant_id, host)
              end

            should_record || has_possible_rules
          else
            # No tenant_id - no interception needed
            false
          end

        if should_intercept do
          Logger.info(
            "[CONNECT] Intercepting traffic for #{host}:#{port} (routing rules or recording enabled)"
          )

          handle_connect_with_protocol_detection(
            socket,
            request_data,
            host,
            port,
            request_start_time,
            user_id,
            auth_info
          )
        else
          Logger.info("[CONNECT] Passthrough mode for #{host}:#{port} (no rules, not recorded)")
          handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data)
        end
    end
  end

  defp handle_connect_with_protocol_detection(
         socket,
         request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    # Intercept traffic to detect protocol (TLS, HTTP, etc.)
    # This allows us to inspect and record both HTTP and HTTPS requests
    Logger.info("[CONNECT] Intercepting traffic for #{host}:#{port} to detect protocol")

    # Use intercepted mode for protocol detection
    handle_intercepted_connect(
      socket,
      request_data,
      host,
      port,
      request_start_time,
      user_id,
      auth_info
    )
  end

  defp handle_passthrough_connect(socket, host, port, _user_id, auth_info, request_data) do
    Logger.info("[CONNECT] 🔓 PASSTHROUGH mode for ignored host: #{host}:#{port}")

    # Track intentional passthrough (ignored hosts)
    tenant_id = Map.get(auth_info, :tenant_id)
    client_ip = get_client_ip(socket)

    if tenant_id do
      # Emit telemetry event for intentional passthrough connection
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          client_ip: client_ip,
          timestamp: System.system_time(:millisecond)
        }
      )
    end

    # Connect to upstream server first
    Logger.info("[CONNECT] Connecting to upstream #{host}:#{port}...")

    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false, packet: :raw]) do
      {:ok, upstream_socket} ->
        Logger.info("[CONNECT] Connected to upstream #{host}:#{port}")

        # Send 200 Connection established to client
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.info("[CONNECT] Sending response: 200 Connection established")

        case send_to_socket(socket, response) do
          :ok ->
            Logger.info("[CONNECT] Response sent successfully, starting tunnel")
            # Set client socket to raw mode for tunneling
            :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
            # Simple tunnel without recording or decryption
            tunnel_data(socket, upstream_socket, tenant_id, host)

          {:error, reason} ->
            Logger.error("[CONNECT] Failed to send response: #{inspect(reason)}")
            :gen_tcp.close(upstream_socket)
            :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.error(
          "[CONNECT] Failed to connect to upstream #{host}:#{port}: #{inspect(reason)}"
        )

        # Send error response to client with details
        headers = Map.get(request_data, :headers, [])
        Logger.info("[CONNECT] Sending error response: 502 Bad Gateway")
        send_error_response(socket, 502, "Bad Gateway", headers, reason)
        :gen_tcp.close(socket)
    end
  end

  # Removed duplicate handle_http_intercepted_connect - now using protocol detection instead

  defp handle_intercepted_connect(
         socket,
         request_data,
         host,
         port,
         _request_start_time,
         user_id,
         auth_info
       ) do
    # Don't record CONNECT requests - they're just tunnel setup
    Logger.info("[CONNECT] 🔍 Preparing interception for #{host}:#{port} - will detect protocol")

    # Generate certificate for this domain (used if TLS is detected)
    Logger.info("[CONNECT] Getting certificate for #{host}...")
    tenant_id = Map.get(auth_info, :tenant_id)

    case ReactiveProxy.SSL.CertificateManager.get_certificate_for_domain(host, tenant_id) do
      {:ok, cert_file, key_file} ->
        # Handle the 2-tuple format (just file paths)
        Logger.info("[CONNECT] Got certificate for #{host}, setting up SSL termination")

        # Send 200 Connection established
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.info("[CONNECT] Sending response: 200 Connection established")

        case send_to_socket(socket, response) do
          :ok ->
            Logger.info("[CONNECT] Response sent successfully, detecting tunnel protocol")

            # Set socket to raw mode and ensure we control it
            :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
            :gen_tcp.controlling_process(socket, self())

            # Get tenant_id for ALPN protocol selection
            tenant_id = Map.get(auth_info, :tenant_id)

            # Get ALPN protocols based on tenant's client protocol preference
            alpn_protocols = get_alpn_protocols(tenant_id)

            # Detect what protocol the client is actually sending through the tunnel
            # Read 1 byte to peek, then push it back with unrecv
            case :gen_tcp.recv(socket, 1, 1000) do
              {:ok, <<first_byte>>} ->
                # Push the byte back to the socket buffer
                case :gen_tcp.unrecv(socket, <<first_byte>>) do
                  :ok ->
                    cond do
                      # TLS handshake detected (0x16)
                      first_byte == 0x16 ->
                        Logger.info("[CONNECT] TLS detected (byte 0x16), starting SSL MITM")

                        # Now perform SSL handshake with the full ClientHello intact
                        case :ssl.handshake(
                               socket,
                               [
                                 certfile: cert_file,
                                 keyfile: key_file,
                                 verify: :verify_none,
                                 fail_if_no_peer_cert: false,
                                 mode: :binary,
                                 active: false,
                                 packet: :raw,
                                 versions: [:"tlsv1.2", :"tlsv1.3"],
                                 alpn_preferred_protocols: alpn_protocols
                               ],
                               5000
                             ) do
                          {:ok, ssl_socket} ->
                            Logger.info("[CONNECT] SSL handshake succeeded for #{host}")
                            :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

                            handle_ssl_requests(
                              ssl_socket,
                              host,
                              port,
                              request_data.client_ip,
                              user_id,
                              auth_info
                            )

                          {:error, reason} ->
                            Logger.error("[CONNECT] SSL handshake failed: #{inspect(reason)}")
                            Logger.info("[CONNECT] Falling back to tunnel for #{host}")

                            # Record client handshake error
                            record_client_handshake_error(
                              tenant_id,
                              host,
                              port,
                              reason,
                              cert_file
                            )

                            fallback_to_tunnel(
                              socket,
                              host,
                              port,
                              tenant_id,
                              request_data.client_ip
                            )
                        end

                      # HTTP method detected (G, P, D, H, O, C, T for GET, POST, PUT, DELETE, HEAD,
                      # OPTIONS, PATCH, CONNECT, TRACE)
                      first_byte in [?G, ?P, ?D, ?H, ?O, ?C, ?T] ->
                        Logger.info(
                          "[CONNECT] Plain HTTP detected (byte #{<<first_byte>>}), processing HTTP requests"
                        )

                        # Switch socket to HTTP binary mode to parse requests
                        # The first byte is already back in the buffer thanks to unrecv
                        # Increase packet size limit for long URIs (WebSocket requests with many query params)
                        :inet.setopts(socket,
                          packet: :http_bin,
                          packet_size: 65_536,
                          active: false
                        )

                        # Process plain HTTP requests through the normal pipeline
                        # Use the same connection loop as regular HTTP connections
                        handle_http1_connection(socket, <<>>, user_id, request_data.client_ip)

                      # Unknown protocol - default to SSL attempt
                      true ->
                        Logger.warning(
                          "[CONNECT] Unknown protocol (0x#{Integer.to_string(first_byte, 16)}), trying SSL"
                        )

                        case :ssl.handshake(
                               socket,
                               [
                                 certfile: cert_file,
                                 keyfile: key_file,
                                 verify: :verify_none,
                                 fail_if_no_peer_cert: false,
                                 mode: :binary,
                                 active: false,
                                 packet: :raw,
                                 versions: [:"tlsv1.2", :"tlsv1.3"]
                               ],
                               5000
                             ) do
                          {:ok, ssl_socket} ->
                            Logger.info("[CONNECT] SSL handshake succeeded for #{host}")
                            :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

                            handle_ssl_requests(
                              ssl_socket,
                              host,
                              port,
                              request_data.client_ip,
                              user_id,
                              auth_info
                            )

                          {:error, reason} ->
                            Logger.error("[CONNECT] SSL handshake failed: #{inspect(reason)}")
                            Logger.info("[CONNECT] Falling back to tunnel for #{host}")

                            # Record client handshake error
                            record_client_handshake_error(
                              tenant_id,
                              host,
                              port,
                              reason,
                              cert_file
                            )

                            fallback_to_tunnel(
                              socket,
                              host,
                              port,
                              tenant_id,
                              request_data.client_ip
                            )
                        end
                    end

                  {:error, unrecv_error} ->
                    Logger.error("[CONNECT] unrecv failed: #{inspect(unrecv_error)}")
                    :gen_tcp.close(socket)
                end

              {:error, :timeout} ->
                Logger.warning("[CONNECT] Timeout waiting for tunnel data")
                :gen_tcp.close(socket)

              {:error, reason} ->
                Logger.error("[CONNECT] Failed to read from tunnel: #{inspect(reason)}")
                :gen_tcp.close(socket)
            end

          {:error, reason} ->
            Logger.error("[CONNECT] Failed to send response: #{inspect(reason)}")
            # Don't record CONNECT failures
        end

      {:ok, {_private_key, _certificate, cert_file, key_file}} ->
        # Handle the 4-tuple format (with key and cert data)
        Logger.info("[CONNECT] Got certificate for #{host}, setting up SSL termination")

        # Send 200 Connection established
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.info("[CONNECT] Sending response: 200 Connection established")

        case send_to_socket(socket, response) do
          :ok ->
            Logger.info("[CONNECT] Response sent successfully, detecting tunnel protocol")

            # Set socket to raw mode and ensure we control it
            :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
            :gen_tcp.controlling_process(socket, self())

            # Get tenant_id for ALPN protocol selection
            tenant_id = Map.get(auth_info, :tenant_id)

            # Get ALPN protocols based on tenant's client protocol preference
            alpn_protocols = get_alpn_protocols(tenant_id)

            # Detect what protocol the client is actually sending through the tunnel
            # Read 1 byte to peek, then push it back with unrecv
            case :gen_tcp.recv(socket, 1, 1000) do
              {:ok, <<first_byte>>} ->
                # Push the byte back to the socket buffer
                case :gen_tcp.unrecv(socket, <<first_byte>>) do
                  :ok ->
                    cond do
                      # TLS handshake detected (0x16)
                      first_byte == 0x16 ->
                        Logger.info("[CONNECT] TLS detected (byte 0x16), starting SSL MITM")

                        # Now perform SSL handshake with the full ClientHello intact
                        case :ssl.handshake(
                               socket,
                               [
                                 certfile: cert_file,
                                 keyfile: key_file,
                                 verify: :verify_none,
                                 fail_if_no_peer_cert: false,
                                 mode: :binary,
                                 active: false,
                                 packet: :raw,
                                 versions: [:"tlsv1.2", :"tlsv1.3"],
                                 alpn_preferred_protocols: alpn_protocols
                               ],
                               5000
                             ) do
                          {:ok, ssl_socket} ->
                            Logger.info("[CONNECT] SSL handshake succeeded for #{host}")
                            :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

                            handle_ssl_requests(
                              ssl_socket,
                              host,
                              port,
                              request_data.client_ip,
                              user_id,
                              auth_info
                            )

                          {:error, reason} ->
                            Logger.error("[CONNECT] SSL handshake failed: #{inspect(reason)}")
                            Logger.info("[CONNECT] Falling back to tunnel for #{host}")

                            # Record client handshake error
                            record_client_handshake_error(
                              tenant_id,
                              host,
                              port,
                              reason,
                              cert_file
                            )

                            fallback_to_tunnel(
                              socket,
                              host,
                              port,
                              tenant_id,
                              request_data.client_ip
                            )
                        end

                      # HTTP method detected (G, P, D, H, O, C, T for GET, POST, PUT, DELETE, HEAD,
                      # OPTIONS, PATCH, CONNECT, TRACE)
                      first_byte in [?G, ?P, ?D, ?H, ?O, ?C, ?T] ->
                        Logger.info(
                          "[CONNECT] Plain HTTP detected (byte #{<<first_byte>>}), processing HTTP requests"
                        )

                        # Switch socket to HTTP binary mode to parse requests
                        # The first byte is already back in the buffer thanks to unrecv
                        # Increase packet size limit for long URIs (WebSocket requests with many query params)
                        :inet.setopts(socket,
                          packet: :http_bin,
                          packet_size: 65_536,
                          active: false
                        )

                        # Process plain HTTP requests through the normal pipeline
                        # Use the same connection loop as regular HTTP connections
                        handle_http1_connection(socket, <<>>, user_id, request_data.client_ip)

                      # Unknown protocol - default to SSL attempt
                      true ->
                        Logger.warning(
                          "[CONNECT] Unknown protocol (0x#{Integer.to_string(first_byte, 16)}), trying SSL"
                        )

                        case :ssl.handshake(
                               socket,
                               [
                                 certfile: cert_file,
                                 keyfile: key_file,
                                 verify: :verify_none,
                                 fail_if_no_peer_cert: false,
                                 mode: :binary,
                                 active: false,
                                 packet: :raw,
                                 versions: [:"tlsv1.2", :"tlsv1.3"]
                               ],
                               5000
                             ) do
                          {:ok, ssl_socket} ->
                            Logger.info("[CONNECT] SSL handshake succeeded for #{host}")
                            :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

                            handle_ssl_requests(
                              ssl_socket,
                              host,
                              port,
                              request_data.client_ip,
                              user_id,
                              auth_info
                            )

                          {:error, reason} ->
                            Logger.error("[CONNECT] SSL handshake failed: #{inspect(reason)}")
                            Logger.info("[CONNECT] Falling back to tunnel for #{host}")

                            # Record client handshake error
                            record_client_handshake_error(
                              tenant_id,
                              host,
                              port,
                              reason,
                              cert_file
                            )

                            fallback_to_tunnel(
                              socket,
                              host,
                              port,
                              tenant_id,
                              request_data.client_ip
                            )
                        end
                    end

                  {:error, unrecv_error} ->
                    Logger.error("[CONNECT] unrecv failed: #{inspect(unrecv_error)}")
                    :gen_tcp.close(socket)
                end

              {:error, :timeout} ->
                Logger.warning("[CONNECT] Timeout waiting for tunnel data")
                :gen_tcp.close(socket)

              {:error, reason} ->
                Logger.error("[CONNECT] Failed to read from tunnel: #{inspect(reason)}")
                :gen_tcp.close(socket)
            end

          {:error, reason} ->
            Logger.error("[CONNECT] Failed to send response: #{inspect(reason)}")
            # Don't record CONNECT failures
        end

      {:error, reason} ->
        Logger.error("[CONNECT] Failed to get certificate for #{host}: #{reason}")
        Logger.info("[CONNECT] Falling back to passthrough mode")

        # Track fallback due to certificate generation failure
        if tenant_id do
          PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
            type: :https_fallback,
            host: host,
            reason: :certificate_generation_failed
          })
        end

        # Fall back to passthrough mode
        handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data)
    end
  end

  defp handle_mocked_connect(
         socket,
         request_data,
         host,
         port,
         mock_id,
         _request_start_time,
         user_id,
         auth_info
       ) do
    # Don't record CONNECT requests - they're just tunnel setup
    Logger.info(
      "[CONNECT] 🎭 MOCK mode for #{host}:#{port} (mock_id: #{mock_id}) - will terminate SSL without upstream"
    )

    # Generate certificate for this domain
    Logger.info("[CONNECT] Getting certificate for mocked #{host}...")
    tenant_id = Map.get(auth_info, :tenant_id)

    case ReactiveProxy.SSL.CertificateManager.get_certificate_for_domain(host, tenant_id) do
      {:ok, {_private_key, _certificate}} ->
        Logger.info(
          "[CONNECT] Got certificate for #{host}, setting up SSL termination for mocked requests"
        )

        # Send 200 Connection established
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.info("[CONNECT] Sending response: 200 Connection established (mock)")

        case send_to_socket(socket, response) do
          :ok ->
            Logger.info("[CONNECT] Response sent successfully for mocked connection")

            # Set socket to raw mode for SSL
            :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
            :gen_tcp.controlling_process(socket, self())

            # Get certificate files
            cert_name = ReactiveProxy.SSL.CertificateManager.get_cert_name_for_host(host)

            certs_dir =
              Application.get_env(:reactive_proxy, :storage_paths, [])[:ssl_certs_dir] ||
                "priv/ssl/certs"

            cert_file = Path.join(certs_dir, "#{cert_name}.pem")
            key_file = Path.join(certs_dir, "#{cert_name}-key.pem")

            # Handle SSL termination with mock-only mode
            handle_mocked_ssl_termination(
              socket,
              host,
              port,
              key_file,
              cert_file,
              mock_id,
              user_id,
              auth_info,
              request_data.client_ip
            )

          {:error, reason} ->
            Logger.error("Failed to send CONNECT response for mock: #{inspect(reason)}")
            # Don't record CONNECT failures
        end

      {:error, reason} ->
        Logger.error("Failed to get certificate for mocked #{host}: #{reason}")

        # Send error to client with details
        headers = Map.get(request_data, :headers, [])
        send_error_response(socket, 502, "Bad Gateway", headers, reason)
    end
  end

  defp handle_mocked_ssl_termination(
         client_socket,
         host,
         port,
         key_file,
         cert_file,
         mock_mock_id,
         _user_id,
         auth_info,
         real_client_ip
       ) do
    Logger.info(
      "🎭 Starting SSL termination for MOCKED connection to #{host} - NO upstream connection"
    )

    # Use the real client IP from PROXY protocol if available, otherwise get from socket
    client_ip = real_client_ip || get_client_ip(client_socket)
    Logger.info("Using client IP for mocked SSL requests: #{client_ip}")

    # Get tenant_id for error recording
    tenant_id = Map.get(auth_info, :tenant_id)

    # SSL options with certificate files and ALPN support
    ssl_opts = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.2", :"tlsv1.3"],
      alpn_preferred_protocols: ["h2", "http/1.1"]
    ]

    Logger.debug("SSL options configured for mocked #{host}, attempting SSL handshake with ALPN")

    try do
      # Ensure socket is in the right state for SSL
      :inet.setopts(client_socket, [{:active, false}, {:mode, :binary}, {:packet, :raw}])

      # Try SSL handshake with client
      case :ssl.handshake(client_socket, ssl_opts, 10_000) do
        {:ok, ssl_socket} ->
          Logger.info("🔓 SSL handshake SUCCESS for MOCKED #{host}")

          # Check which protocol was negotiated via ALPN
          negotiated_protocol = :ssl.negotiated_protocol(ssl_socket)

          Logger.info(
            "[SSL MOCK] ALPN negotiated protocol for #{host}: #{inspect(negotiated_protocol)}"
          )

          case negotiated_protocol do
            {:ok, "h2"} ->
              # HTTP/2 was negotiated - mocked responses don't support HTTP/2 yet
              # Fall back to HTTP/1.1 for mock responses
              Logger.warning(
                "[SSL MOCK] HTTP/2 requested but not supported for mocked responses, using HTTP/1.1"
              )

              # Set up for HTTP packet parsing
              :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

              # Handle all SSL requests as mocked - never connect to upstream
              handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, mock_mock_id)

            _ ->
              # HTTP/1.1 or no ALPN - use HTTP/1.1 handler
              Logger.info("[SSL MOCK] Using HTTP/1.1 handler for mocked #{host}")

              # Set up for HTTP packet parsing
              :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

              # Handle all SSL requests as mocked - never connect to upstream
              handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, mock_mock_id)
          end

        {:error, reason} ->
          Logger.error("SSL handshake failed for mocked #{host}: #{inspect(reason)}")

          # Record client handshake error
          record_client_handshake_error(tenant_id, host, port, reason, cert_file)

          # Close the connection
          :gen_tcp.close(client_socket)
      end
    rescue
      error ->
        Logger.error("Exception in mocked SSL termination for #{host}: #{inspect(error)}")
        :gen_tcp.close(client_socket)
    catch
      :exit, reason ->
        Logger.error("Process exit during mocked SSL termination for #{host}: #{inspect(reason)}")
        :gen_tcp.close(client_socket)
        :error
    end
  end

  # Get ALPN protocols based on tenant's client protocol preference
  defp get_alpn_protocols(tenant_id) do
    settings = ReactiveProxy.SettingsCache.get_settings(tenant_id)
    client_protocol_preference = Map.get(settings, :client_protocol_preference, :http1_only)

    alpn_protocols =
      case client_protocol_preference do
        :auto -> ["h2", "http/1.1"]
        :http1_only -> ["http/1.1"]
      end

    Logger.debug(
      "[ALPN] Tenant #{tenant_id} client_protocol_preference: #{client_protocol_preference}, ALPN: #{inspect(alpn_protocols)}"
    )

    alpn_protocols
  end

  # Perform the actual SSL server handshake with multiple approaches

  defp handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info) do
    # Check ALPN negotiated protocol FIRST before parsing
    # Note: In OTP 26+, :ssl.negotiated_protocol/1 returns {:ok, protocol} or :undefined
    negotiated_protocol = :ssl.negotiated_protocol(ssl_socket)

    Logger.debug("[SSL] ALPN negotiated: #{inspect(negotiated_protocol)} for #{host}")

    case negotiated_protocol do
      {:ok, "h2"} ->
        # HTTP/2 was negotiated - validate preface and hand off to HTTP/2 handler
        Logger.info("[SSL] HTTP/2 negotiated via ALPN for #{host}, validating connection preface")

        # IMPORTANT: Set socket to raw mode for reading the HTTP/2 preface
        # The socket must be in raw mode to read binary data
        :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])

        # Read and validate the HTTP/2 connection preface (24 bytes)
        # RFC 7540 Section 3.5: ALL HTTP/2 connections (h2c and h2) MUST send the preface
        # The preface is: "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" (24 bytes)
        expected_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

        case :ssl.recv(ssl_socket, 24, 5000) do
          {:ok, ^expected_preface} ->
            Logger.info("[SSL] HTTP/2 preface validated for #{host}, starting handler")
            connection_id = :erlang.unique_integer([:positive])

            ReactiveProxy.Proxy.Http2Handler.handle_connection(
              ssl_socket,
              # No additional data after preface
              <<>>,
              connection_id,
              client_ip,
              user_id,
              auth_info,
              # socket_type
              :ssl,
              # settings_sent (HTTP/2 handler will send settings)
              false
            )

          {:ok, invalid_preface} ->
            Logger.error("[SSL] Invalid HTTP/2 preface for #{host}: #{inspect(invalid_preface)}")

            :ssl.close(ssl_socket)

          {:error, reason} ->
            Logger.error("[SSL] Failed to read HTTP/2 preface for #{host}: #{inspect(reason)}")

            :ssl.close(ssl_socket)
        end

      _ ->
        # HTTP/1.1 or no ALPN - parse as HTTP/1.1
        Logger.debug("[SSL] No HTTP/2 ALPN negotiated for #{host}, parsing as HTTP/1.1")

        # IMPORTANT: Set socket to http_bin packet mode for HTTP/1.1 parsing
        # parse_ssl_request expects the socket to be in :http_bin mode to receive
        # parsed {:http_request, ...} tuples with binary strings (not charlists)
        :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

        # Extract tenant_id from auth_info for domain filtering
        tenant_id = if auth_info, do: Map.get(auth_info, :tenant_id), else: nil

        case parse_ssl_request(ssl_socket, client_ip, tenant_id, host) do
          {:ok, request_data} ->
            # Add client_protocol to request_data
            request_data = Map.put(request_data, :client_protocol, "HTTP/1.1")

            Logger.debug("[SSL] Processing as HTTP/1.1 for #{host}")

            # Add URL components for test matching (TestMatcher builds URL from components)
            path =
              case request_data.uri do
                {:abs_path, p} -> p
                {:absoluteURI, _scheme, _host, _port, p} -> p
                uri when is_binary(uri) -> uri
                other -> to_string(other)
              end

            request_data =
              request_data
              |> Map.put(:scheme, "https")
              |> Map.put(:host, host)
              |> Map.put(:port, port)
              |> Map.put(:path, path)

            # ALWAYS try test/mock matching first (just like routing rules)
            # This is the primary mechanism for test matching, not the Mock-ID header
            start_time = System.monotonic_time(:millisecond)

            case ReactiveProxy.Testing.TestExecutor.execute(request_data, tenant_id) do
              {:ok, mock_response} ->
                # Found a matching test based on conditions
                response_time_ms = System.monotonic_time(:millisecond) - start_time
                response = ReactiveProxy.Testing.TestExecutor.create_response(mock_response)

                Logger.info(
                  "✅ Test matched by conditions! Returning mocked HTTPS response: #{response.status}"
                )

                record_mock_exchange(
                  request_data,
                  response,
                  response_time_ms,
                  tenant_id,
                  user_id,
                  mock_response,
                  auth_info
                )

                send_ssl_response_to_client(ssl_socket, response)
                handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info)

              {:spy_and_continue, assert_info} ->
                # Found a matching spy test - let request proceed normally
                # but mark it for assertion evaluation after receiving response
                Logger.info(
                  "🔍 Spy test matched! Continuing with request for validation: #{assert_info.test_name}"
                )

                # Add assertion info to request_data for post-response evaluation
                request_data_with_assert = Map.put(request_data, :spy_test_info, assert_info)

                process_normal_ssl_request(
                  ssl_socket,
                  request_data_with_assert,
                  host,
                  port,
                  client_ip,
                  user_id,
                  auth_info
                )

              {:error, reason} ->
                # No test match, continue with normal SSL request processing
                Logger.info("❌ No test matched for HTTPS request: #{inspect(reason)}")

                process_normal_ssl_request(
                  ssl_socket,
                  request_data,
                  host,
                  port,
                  client_ip,
                  user_id,
                  auth_info
                )
            end

          {:error, :closed} ->
            Logger.debug("SSL connection closed by client for #{host}")
            :ssl.close(ssl_socket)

          {:error, :timeout} ->
            # Idle connection timeout - browser opened connection but never sent a request
            # This is normal browser connection pooling behavior, not an error
            Logger.debug("SSL connection idle timeout for #{host} (browser connection pool)")
            :ssl.close(ssl_socket)

          {:error, {:invalid_request, raw_data}} ->
            # Log a sample of the invalid data for debugging (truncate for safety)
            sample = String.slice(raw_data || "", 0, 200)

            Logger.warning(
              "Invalid request format for #{host} - appears to be non-HTTP data: #{inspect(sample)}"
            )

            # Send a 400 Bad Request response before closing
            send_ssl_error_response(ssl_socket, 400, "Bad Request - Invalid HTTP Format")
            :ssl.close(ssl_socket)

          {:error, reason} ->
            Logger.error("Failed to parse SSL request for #{host}: #{inspect(reason)}")
            send_ssl_error_response(ssl_socket, 400, "Bad Request")
            :ssl.close(ssl_socket)
        end
    end
  end

  defp handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, mock_mock_id) do
    # For fully mocked requests, we don't have tenant_id context available
    # Domain filtering won't apply here (mocked requests are special case)
    case parse_ssl_request(ssl_socket, client_ip, nil, host) do
      {:ok, request_data} ->
        Logger.info(
          "🎭 MOCKED HTTPS REQUEST: #{request_data.method} #{inspect(request_data.uri)} (using mock ID: #{mock_mock_id})"
        )

        # Always use the mock request ID from the CONNECT header
        # The actual request might not have the header, so we use the one from CONNECT
        handle_mocked_ssl_request_with_id(ssl_socket, mock_mock_id, host, port, client_ip)

      {:error, :closed} ->
        Logger.debug("SSL connection closed by client for mocked #{host}")
        :ssl.close(ssl_socket)

      {:error, :timeout} ->
        # Idle connection timeout - browser connection pooling
        Logger.debug("SSL connection idle timeout for mocked #{host} (browser connection pool)")
        :ssl.close(ssl_socket)

      {:error, {:invalid_request, raw_data}} ->
        # Log a sample of the invalid data for debugging
        sample = String.slice(raw_data || "", 0, 200)
        Logger.warning("Invalid request format for mocked #{host}: #{inspect(sample)}")

        # Send a 400 Bad Request response before closing
        send_ssl_error_response(ssl_socket, 400, "Bad Request - Invalid HTTP Format")
        :ssl.close(ssl_socket)

      {:error, reason} ->
        Logger.error("Failed to parse SSL request for mocked #{host}: #{inspect(reason)}")
        send_ssl_error_response(ssl_socket, 400, "Bad Request")
        :ssl.close(ssl_socket)
    end
  end

  defp handle_mocked_ssl_request_with_id(ssl_socket, test_id, host, port, client_ip) do
    Logger.info("🎭 Retrieving test response for ID: #{test_id}")

    # Get tenant_id from process dictionary (set during connection handling)
    tenant_id = Process.get(:tenant_id)

    case ReactiveProxy.Testing.TestExecutor.get_test_response(test_id, tenant_id) do
      {:ok, test_response} ->
        # Create a Req.Response from the test data
        response = ReactiveProxy.Testing.TestExecutor.create_response(test_response)

        Logger.info(
          "✅ Returning test HTTPS response: #{response.status} (no upstream connection)"
        )

        # Send the test response through SSL socket
        send_ssl_response_to_client(ssl_socket, response)

        # Continue handling more requests on this SSL connection
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id)

      {:error, :not_found, message} ->
        Logger.warning("❌ Test failed - request not found: #{test_id}")

        error_response =
          ReactiveProxy.Testing.TestExecutor.create_error_response(404, message, test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id)

      {:error, :test_disabled, message} ->
        Logger.warning("❌ Test failed - test disabled: #{test_id}")

        error_response =
          ReactiveProxy.Testing.TestExecutor.create_error_response(404, message, test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id)

      {:error, :test_not_found} ->
        Logger.warning("❌ Test not found: #{test_id}")

        error_response =
          ReactiveProxy.Testing.TestExecutor.create_error_response(404, "Test not found", test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id)

      {:error, _reason, message} ->
        Logger.error("❌ Test failed with error: #{message}")

        error_response =
          ReactiveProxy.Testing.TestExecutor.create_error_response(500, message, test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id)
    end
  end

  defp fallback_to_tunnel(client_socket, host, port, tenant_id, client_ip) do
    # Fall back to simple tunneling if SSL termination fails
    Logger.debug("Falling back to simple tunnel for #{host}:#{port}")

    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false]) do
      {:ok, upstream_socket} ->
        Logger.debug("Connected to upstream #{host}:#{port}, starting tunnel")
        tunnel_data(client_socket, upstream_socket, tenant_id, host)

      {:error, tunnel_reason} ->
        Logger.error("Failed to connect to upstream #{host}:#{port}: #{inspect(tunnel_reason)}")

        # Track failed fallback connection
        if tenant_id && client_ip do
          :telemetry.execute(
            [:reactive_proxy, :passthrough, :fallback],
            %{count: 1},
            %{
              tenant_id: tenant_id,
              host: host,
              port: port,
              client_ip: client_ip,
              timestamp: System.system_time(:millisecond),
              reason: :upstream_connection_failed
            }
          )
        end

        :gen_tcp.close(client_socket)
    end
  end

  defp handle_http_request(socket, request_data) do
    # ALWAYS try test/mock matching first (just like routing rules)
    # This is the primary mechanism for test matching, not the Mock-ID header
    tenant_id = Process.get(:tenant_id)
    user_id = Process.get(:user_id)
    auth_info = Process.get(:auth_info) || %{}

    # Try condition-based test matching first
    start_time = System.monotonic_time(:millisecond)

    case ReactiveProxy.Testing.TestExecutor.execute(request_data, tenant_id) do
      {:ok, mock_response} ->
        # Found a matching test based on conditions
        response_time_ms = System.monotonic_time(:millisecond) - start_time
        response = ReactiveProxy.Testing.TestExecutor.create_response(mock_response)

        Logger.info("✅ Test matched by conditions! Returning mocked response: #{response.status}")

        record_mock_exchange(
          request_data,
          response,
          response_time_ms,
          tenant_id,
          user_id,
          mock_response,
          auth_info
        )

        send_response_to_client(socket, response)
        handle_http_connection_loop(socket, %{client_ip: request_data.client_ip})

      {:spy_and_continue, assert_info} ->
        # Found a matching spy test - let request proceed normally
        # but mark it for assertion evaluation after receiving response
        Logger.info(
          "🔍 Spy test matched! Continuing with request for validation: #{assert_info.test_name}"
        )

        # Add assertion info to request_data for post-response evaluation
        request_data_with_assert = Map.put(request_data, :spy_test_info, assert_info)

        handle_normal_http_request(socket, request_data_with_assert)

      {:error, reason} ->
        # No test match, continue with normal request processing
        Logger.info("❌ No test matched for HTTP request: #{inspect(reason)}")
        handle_normal_http_request(socket, request_data)
    end
  end

  defp process_normal_ssl_request(
         ssl_socket,
         request_data,
         host,
         port,
         client_ip,
         user_id,
         auth_info
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)

    # Check if this is a WebSocket upgrade request
    if WebSocketHandler.websocket_upgrade?(request_data.headers) do
      # Add auth_info and user_id to request_data for WebSocket handling
      request_data_with_auth =
        request_data
        |> Map.put(:auth_info, auth_info)
        |> Map.put(:user_id, user_id)

      handle_websocket_upgrade(ssl_socket, request_data_with_auth)
    else
      # Continue with HTTPS request processing
      Logger.info(
        "🔓 INTERCEPTED HTTPS REQUEST: #{request_data.method} #{inspect(request_data.uri)} to #{host} from #{client_ip}"
      )

      # Build URL for the request
      url = build_url_from_request(request_data, host, port)

      # IMPORTANT: Apply routing rules FIRST, regardless of recording mode
      # This ensures rules work in both "Record All" and "Record Selected" modes
      request_data_with_rules =
        if tenant_id do
          apply_routing_rules(request_data, url, tenant_id)
        else
          request_data
        end

      # Update host/port if routing rules changed the destination
      {final_host, final_port} =
        if request_data_with_rules[:transformed_url] do
          case URI.parse(request_data_with_rules[:transformed_url]) do
            %URI{host: new_host, port: new_port} when is_binary(new_host) ->
              {new_host,
               new_port ||
                 if(
                   String.starts_with?(
                     request_data_with_rules[:transformed_url],
                     "https://"
                   ),
                   do: 443,
                   else: 80
                 )}

            _ ->
              {host, port}
          end
        else
          {host, port}
        end

      # Determine if exchange should be recorded based on:
      # 1. Recording mode and host ignore/record lists
      # 2. Routing rules compiler options (record_exchanges flag)
      # 3. Rate limiting settings
      is_host_ignored = should_ignore_host?(host, tenant_id)

      should_record =
        not is_host_ignored &&
          should_record_exchange(request_data_with_rules, tenant_id) &&
          should_record_based_on_rate_limit(tenant_id)

      # Log passthrough if host is ignored
      if is_host_ignored && tenant_id do
        Logger.info(
          "[HTTPS] Recording disabled for #{host} (recording mode: #{Settings.get_recording_mode(tenant_id)})"
        )

        PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
          type: :intentional,
          host: host,
          connection_count: 1
        })
      end

      # Only broadcast if recording is enabled
      prepared_request =
        if should_record do
          # For streaming bodies, just pass original size and keep the tuple
          # The body will be prepared for recording later, after streaming completes
          original_body_size =
            case request_data_with_rules.body do
              {:stream, size_or_chunked, _socket, _collector, _result_pid} ->
                if is_integer(size_or_chunked), do: size_or_chunked, else: nil

              _ ->
                nil
            end

          HttpExchangeRecorder.broadcast_request(
            request_data_with_rules,
            url,
            user_id,
            auth_info,
            original_body_size
          )
        else
          # Return a minimal structure for non-recorded requests
          %{request_data: request_data_with_rules, url: url, user_id: user_id}
        end

      # Start timing the upstream request
      request_start_time = System.monotonic_time(:millisecond)

      # Make upstream HTTPS request with potentially transformed host
      Logger.debug("About to make upstream HTTPS request for #{final_host}")

      upstream_result =
        make_upstream_https_request(
          request_data_with_rules,
          final_host,
          final_port,
          tenant_id,
          client_socket: ssl_socket
        )

      Logger.debug("Upstream request result: #{inspect(upstream_result)}")

      case upstream_result do
        {:ok, {response, retry_count}} ->
          handle_successful_ssl_response(
            ssl_socket,
            response,
            request_data_with_rules,
            prepared_request,
            should_record,
            tenant_id,
            request_start_time,
            retry_count,
            host,
            port,
            client_ip,
            user_id,
            auth_info
          )

        {:error, reason} ->
          handle_failed_ssl_response(
            ssl_socket,
            reason,
            request_data,
            prepared_request,
            should_record,
            request_start_time,
            host,
            port,
            client_ip,
            user_id,
            auth_info
          )
      end
    end
  end

  defp handle_successful_ssl_response(
         ssl_socket,
         response,
         request_data_with_rules,
         prepared_request,
         should_record,
         tenant_id,
         request_start_time,
         retry_count,
         host,
         port,
         client_ip,
         user_id,
         auth_info
       ) do
    response_time = System.monotonic_time(:millisecond) - request_start_time

    # CRITICAL: Normalize headers format from Mint
    # Mint returns headers as list of tuples: [{"key", "value"}, ...]
    # But we need map with list values: %{"key" => ["value"]}
    response =
      if is_list(response.headers) do
        headers_map =
          response.headers
          |> Enum.group_by(fn {k, _v} -> k end, fn {_k, v} -> v end)

        %{response | headers: headers_map}
      else
        response
      end

    # Enhanced logging for redirects
    if response.status in [301, 302, 303, 307, 308] do
      location = get_header_value(response.headers, "location")

      Logger.info(
        "🔄 REDIRECT #{response.status} from #{host}: #{inspect(request_data_with_rules.uri)} -> #{location}"
      )

      # Check for potential redirect loops
      check_redirect_loop(request_data_with_rules, host, location)
    else
      Logger.info("🔒 UPSTREAM RESPONSE from #{host}: #{response.status}")
    end

    # Add Content-Length to response headers for recording
    # (we remove Transfer-Encoding and add Content-Length when forwarding)
    # Don't modify headers for streamed responses
    # (they have body_capture_result_pid and already have correct transfer-encoding: chunked)
    response_with_content_length =
      if Map.has_key?(response, :body_capture_result_pid) do
        response
      else
        if response.body do
          content_length = byte_size(response.body)

          updated_headers =
            response.headers
            |> Map.delete("transfer-encoding")
            |> Map.put("content-length", [Integer.to_string(content_length)])

          %{response | headers: updated_headers}
        else
          response
        end
      end

    # Apply response transformations if rules were applied
    final_response =
      if tenant_id && request_data_with_rules[:routing_rules_applied] do
        request_id =
          request_data_with_rules[:request_id] || generate_request_id()

        case RoutingRuleEngine.apply_response_transformations(
               response_with_content_length,
               request_id,
               tenant_id
             ) do
          {:ok, transformed_response} ->
            Logger.debug("Applied response transformations for SSL request #{request_id}")

            transformed_response

          {:error, reason} ->
            Logger.error("Failed to apply response transformations: #{inspect(reason)}")

            response_with_content_length
        end
      else
        response_with_content_length
      end

    # Evaluate assertions first (if this was an spy test) to get result for headers
    assertion_result =
      if should_record do
        if spy_test_info = Map.get(request_data_with_rules, :spy_test_info) do
          case Ash.get(
                 ReactiveProxy.Testing.Test,
                 spy_test_info.test_id,
                 actor: :system,
                 authorize?: false,
                 tenant: tenant_id
               ) do
            {:ok, test} ->
              # Evaluate assertions synchronously to get result for headers
              {status, assertion_results, _evaluation_duration, _test, _request, _response,
               _tenant_id} =
                ReactiveProxy.Testing.TestExecutor.evaluate_assertions_post_response(
                  test,
                  prepared_request,
                  final_response,
                  response_time,
                  tenant_id
                )

              # Test execution is created by HttpExchangeRecorder after exchange is saved
              # (so we have the exchange_id to link them)

              # Return result info for adding headers
              %{
                status: status,
                test_id: spy_test_info.test_id,
                assertion_results: assertion_results
              }

            {:error, error} ->
              Logger.error(
                "[HTTPS] Failed to load test for assertion evaluation: #{inspect(error)}"
              )

              nil
          end
        else
          nil
        end
      else
        # Not recording - no assertion evaluation
        nil
      end

    # Add assertion result headers to the response BEFORE recording
    response_to_record =
      if assertion_result do
        add_assertion_result_headers(final_response, assertion_result)
      else
        final_response
      end

    # Record the exchange with headers included
    if should_record do
      # Add assertion evaluation results and response snapshot to prepared_request for the recorder
      prepared_request_with_assertion =
        if assertion_result do
          Map.update(prepared_request, :spy_test_info, nil, fn info ->
            if info do
              Map.merge(info, %{
                assertion_status: assertion_result.status,
                assertion_results: assertion_result.assertion_results,
                evaluation_duration: 0,
                response_snapshot:
                  build_response_snapshot_for_spy(response_to_record, response_time)
              })
            else
              info
            end
          end)
        else
          prepared_request
        end

      HttpExchangeRecorder.record_exchange_async(
        prepared_request_with_assertion,
        response_to_record,
        response_time,
        retry_count
      )
    end

    # Log passthrough stats if not recording
    if not should_record do
      record_passthrough_stats(
        tenant_id,
        prepared_request,
        final_response,
        response_time,
        "rate_limited_http"
      )
    end

    # Send the response back to client through SSL
    # Skip ONLY if headers_sent=true (response was actually streamed)
    # headers_sent is only true when should_stream_response? returned true
    if Map.get(final_response, :headers_sent, false) do
      # Response was already streamed to client, nothing to do
      :ok
    else
      # For responses that went through streaming setup but weren't actually streamed,
      # we need to retrieve the body from the body_capture_result_pid Agent
      response_to_send =
        if Map.has_key?(final_response, :body_capture_result_pid) &&
             (is_nil(final_response.body) || final_response.body == "") do
          # Retrieve the captured body from the Agent
          Logger.debug(
            "[SSL Response] Retrieving body from capture agent PID: #{inspect(final_response.body_capture_result_pid)}"
          )

          storage_result =
            Agent.get(final_response.body_capture_result_pid, & &1)

          Logger.debug("[SSL Response] Storage result: #{inspect(storage_result)}")

          body =
            case storage_result do
              %{storage_type: :inline_text, content: text_content}
              when is_binary(text_content) ->
                Logger.debug(
                  "[SSL Response] Retrieved inline_text body: #{byte_size(text_content)} bytes"
                )

                text_content

              %{storage_type: :inline_binary, content: binary_content}
              when is_binary(binary_content) ->
                Logger.debug(
                  "[SSL Response] Retrieved inline_binary body: #{byte_size(binary_content)} bytes"
                )

                binary_content

              _ ->
                Logger.warning(
                  "[SSL Response] Unknown storage result format: #{inspect(storage_result)}"
                )

                ""
            end

          %{final_response | body: body}
        else
          Logger.debug(
            "[SSL Response] Sending response with body directly: #{byte_size(final_response.body || "")} bytes"
          )

          final_response
        end

      Logger.debug(
        "[SSL Response] Final response body size: #{byte_size(response_to_send.body || "")} bytes"
      )

      # Use response_to_record which already has assertion headers (if applicable)
      # Need to update it with the captured body if we retrieved it from the agent
      final_response_to_send =
        if response_to_send != final_response do
          # Body was retrieved from capture agent, update response_to_record with it
          if assertion_result do
            add_assertion_result_headers(response_to_send, assertion_result)
          else
            response_to_send
          end
        else
          # Body is same as final_response, use response_to_record directly
          response_to_record
        end

      send_ssl_response_to_client(ssl_socket, final_response_to_send)
    end

    # Continue handling more requests on this SSL connection
    handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info)
  end

  defp handle_failed_ssl_response(
         ssl_socket,
         reason,
         request_data,
         prepared_request,
         should_record,
         request_start_time,
         host,
         port,
         client_ip,
         user_id,
         auth_info
       ) do
    response_time = System.monotonic_time(:millisecond) - request_start_time

    Logger.error("Upstream HTTPS request failed for #{host}: #{inspect(reason)}")

    # Determine appropriate error code based on the error type
    {status_code, status_text} = determine_error_status(reason)

    # Format error body based on Accept header
    {content_type, format} =
      determine_error_content_type(request_data.headers)

    error_body = format_error_body(status_code, status_text, reason, format)

    # Only record failure if recording is enabled
    if should_record do
      HttpExchangeRecorder.record_failed_exchange_async(
        prepared_request,
        reason,
        response_time,
        status_code,
        error_body,
        content_type
      )
    end

    # Record certificate error if it's an SSL/TLS error
    maybe_record_upstream_certificate_error(
      reason,
      request_data,
      prepared_request
    )

    # Create and send error response to client
    error_response = %Req.Response{
      status: status_code,
      headers: %{"content-type" => [content_type]},
      body: error_body
    }

    send_ssl_response_to_client(ssl_socket, error_response)

    # Continue handling more requests on this SSL connection
    handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info)
  end

  defp handle_normal_http_request(socket, request_data) do
    # Check if this is a WebSocket upgrade request
    if WebSocketHandler.websocket_upgrade?(request_data.headers) do
      handle_websocket_upgrade(socket, request_data)
    else
      # Check if this is an HTTP/2 upgrade request (h2c)
      # and if tenant allows HTTP/2
      auth_info = Map.get(request_data, :auth_info, %{})
      tenant_id = Map.get(auth_info, :tenant_id)

      if ReactiveProxy.Proxy.ProtocolDetector.has_h2c_upgrade?(request_data.headers) do
        handle_h2c_upgrade_request(socket, request_data, tenant_id)
      else
        handle_regular_http_request(socket, request_data)
      end
    end
  end

  defp handle_h2c_upgrade_request(socket, request_data, tenant_id) do
    # Check tenant's client protocol preference
    settings = Settings.get_settings(tenant_id)
    client_protocol_preference = Map.get(settings, :client_protocol_preference, :http1_only)

    case client_protocol_preference do
      :auto ->
        # Allow HTTP/2 upgrade
        Logger.info("[HTTP/2] Allowing h2c upgrade for tenant #{tenant_id}")
        # TODO: Implement actual h2c upgrade handling
        # For now, reject with 501 Not Implemented

        # Record this limitation rejection
        url = build_url(request_data)
        auth_info = Map.get(request_data, :auth_info, %{})
        user_id = Map.get(request_data, :user_id)

        should_record = should_record_exchange(request_data, tenant_id)

        if should_record do
          prepared_request =
            HttpExchangeRecorder.broadcast_request(
              request_data,
              url,
              user_id,
              auth_info,
              nil
            )

          error_reason = "HTTP/2 cleartext (h2c) upgrade not yet implemented"

          HttpExchangeRecorder.record_failed_exchange_async(
            prepared_request,
            error_reason,
            0,
            501,
            "HTTP/2 upgrade not yet implemented",
            "text/plain"
          )
        end

        response = """
        HTTP/1.1 501 Not Implemented\r
        Content-Type: text/plain\r
        Content-Length: 40\r
        \r
        HTTP/2 upgrade not yet implemented
        """

        send_to_socket(socket, response)

      _ ->
        # Reject HTTP/2 upgrade, strip headers and process as HTTP/1.1
        Logger.info("[HTTP/2] Rejecting h2c upgrade for tenant #{tenant_id} (http1_only mode)")

        # Remove HTTP/2 upgrade headers
        filtered_headers =
          Enum.reject(request_data.headers, fn {key, _value} ->
            String.downcase(key) in ["upgrade", "http2-settings", "connection"]
          end)

        # Add back Connection: keep-alive for HTTP/1.1
        updated_headers = [{"connection", "keep-alive"} | filtered_headers]

        # Continue processing as regular HTTP/1.1 request
        updated_request_data = %{request_data | headers: updated_headers}
        handle_regular_http_request(socket, updated_request_data)
    end
  end

  defp handle_regular_http_request(socket, request_data) do
    url = build_url(request_data)

    # Extract host from URL to check if it should be ignored
    host = extract_host_from_url(url)

    # Get tenant_id from auth_info
    auth_info = Map.get(request_data, :auth_info, %{})
    tenant_id = Map.get(auth_info, :tenant_id)

    # Apply routing rules if tenant_id is available
    request_data =
      if tenant_id do
        result = apply_routing_rules(request_data, url, tenant_id)

        if result[:transformed_url] do
          Logger.info("HTTP request transformed: #{url} -> #{result[:transformed_url]}")
        end

        result
      else
        request_data
      end

    # Update URL after potential routing transformation
    url =
      if request_data[:transformed_url] do
        request_data[:transformed_url]
      else
        build_url(request_data)
      end

    if should_ignore_host?(host, tenant_id) do
      # For ignored hosts, just forward the request without recording
      handle_passthrough_http(socket, request_data, url, auth_info)
    else
      # Check if recording is enabled based on compiler options and rate limiting
      should_record =
        should_record_exchange(request_data, tenant_id) &&
          should_record_based_on_rate_limit(tenant_id)

      # Normal processing with conditional recording
      request_start_time = System.monotonic_time(:millisecond)

      # Only broadcast if recording is enabled
      user_id = Map.get(request_data, :user_id)

      prepared_request =
        if should_record do
          # For streaming bodies, just pass original size and keep the tuple
          # The body will be prepared for recording later, after streaming completes
          original_body_size =
            case request_data.body do
              {:stream, size_or_chunked, _socket, _collector, _result_pid} ->
                if is_integer(size_or_chunked), do: size_or_chunked, else: nil

              _ ->
                nil
            end

          HttpExchangeRecorder.broadcast_request(
            request_data,
            url,
            user_id,
            auth_info,
            original_body_size
          )
        else
          # Return a minimal structure for non-recorded requests
          %{request_data: request_data, url: url, user_id: user_id}
        end

      # Make upstream request with tenant isolation
      # Pass client socket to enable response streaming for large/chunked responses
      case make_upstream_request(request_data, url, tenant_id, client_socket: socket) do
        {:ok, {response, retry_count}} ->
          response_time = System.monotonic_time(:millisecond) - request_start_time

          # CRITICAL: Normalize headers format from Mint
          # Mint returns headers as list of tuples: [{"key", "value"}, ...]
          # But we need map with list values: %{"key" => ["value"]}
          response =
            if is_list(response.headers) do
              headers_map =
                response.headers
                |> Enum.group_by(fn {k, _v} -> k end, fn {_k, v} -> v end)

              %{response | headers: headers_map}
            else
              response
            end

          # Enhanced logging for redirects
          if response.status in [301, 302, 303, 307, 308] do
            location = get_header_value(response.headers, "location")
            Logger.info("🔄 REDIRECT #{response.status}: #{url} -> #{location}")

            # Check for potential redirect loops
            host = extract_host_from_url(url)
            check_redirect_loop(request_data, host, location)
          end

          # Add Content-Length to response headers for recording
          # (we remove Transfer-Encoding and add Content-Length when forwarding)
          # Don't modify headers for streamed responses
          # (they have body_capture_result_pid and already have correct transfer-encoding: chunked)
          response_with_content_length =
            if Map.has_key?(response, :body_capture_result_pid) do
              response
            else
              if response.body do
                content_length = byte_size(response.body)

                updated_headers =
                  response.headers
                  |> Map.delete("transfer-encoding")
                  |> Map.put("content-length", [Integer.to_string(content_length)])

                %{response | headers: updated_headers}
              else
                response
              end
            end

          # Apply response transformations if we have a tenant_id and rules were applied
          final_response =
            if tenant_id && request_data[:routing_rules_applied] do
              request_id = request_data[:request_id] || generate_request_id()

              case RoutingRuleEngine.apply_response_transformations(
                     response_with_content_length,
                     request_id,
                     tenant_id
                   ) do
                {:ok, transformed_response} ->
                  Logger.debug("Applied response transformations for request #{request_id}")
                  transformed_response

                {:error, reason} ->
                  Logger.error("Failed to apply response transformations: #{inspect(reason)}")
                  response_with_content_length
              end
            else
              response_with_content_length
            end

          # Check if response was already streamed to client
          # A response was only actually streamed if headers_sent is true
          # (small responses use buffering even with response_callback enabled)
          was_streamed = Map.get(final_response, :headers_sent, false)

          # Evaluate assertions first (if this was an spy test) to get result for headers
          assertion_result =
            if should_record do
              if spy_test_info = Map.get(request_data, :spy_test_info) do
                case Ash.get(
                       ReactiveProxy.Testing.Test,
                       spy_test_info.test_id,
                       actor: :system,
                       authorize?: false,
                       tenant: tenant_id
                     ) do
                  {:ok, test} ->
                    # Evaluate assertions synchronously to get result for headers
                    {status, assertion_results, _evaluation_duration, _test, _request, _response,
                     _tenant_id} =
                      ReactiveProxy.Testing.TestExecutor.evaluate_assertions_post_response(
                        test,
                        prepared_request,
                        final_response,
                        response_time,
                        tenant_id
                      )

                    # Test execution is created by HttpExchangeRecorder after exchange is saved
                    # (so we have the exchange_id to link them)

                    # Return result info for adding headers
                    %{
                      status: status,
                      test_id: spy_test_info.test_id,
                      assertion_results: assertion_results
                    }

                  {:error, error} ->
                    Logger.error(
                      "[HTTP] Failed to load test for assertion evaluation: #{inspect(error)}"
                    )

                    nil
                end
              else
                nil
              end
            else
              nil
            end

          # Add assertion result headers to the response BEFORE recording
          response_to_record =
            if assertion_result do
              add_assertion_result_headers(final_response, assertion_result)
            else
              final_response
            end

          # Record the exchange with headers included
          if should_record do
            # Add assertion evaluation results and response snapshot to prepared_request for the recorder
            prepared_request_with_assertion =
              if assertion_result do
                Map.update(prepared_request, :spy_test_info, nil, fn info ->
                  if info do
                    Map.merge(info, %{
                      assertion_status: assertion_result.status,
                      assertion_results: assertion_result.assertion_results,
                      evaluation_duration: 0,
                      response_snapshot:
                        build_response_snapshot_for_spy(response_to_record, response_time)
                    })
                  else
                    info
                  end
                end)
              else
                prepared_request
              end

            HttpExchangeRecorder.record_exchange_async(
              prepared_request_with_assertion,
              response_to_record,
              response_time,
              retry_count
            )
          end

          if not should_record do
            # Not recording - log to passthrough stats (e.g., rate limited)
            record_passthrough_stats(
              tenant_id,
              prepared_request,
              final_response,
              response_time,
              "rate_limited_http"
            )
          end

          # Send response back to client (unless already streamed)
          if was_streamed do
            Logger.debug(
              "Response already streamed to client (#{final_response.streamed_bytes} bytes), skipping send"
            )
          else
            # For responses that went through streaming setup but weren't actually streamed,
            # we need to retrieve the body from the body_capture_result_pid Agent
            response_to_send =
              if Map.has_key?(final_response, :body_capture_result_pid) &&
                   (is_nil(final_response.body) || final_response.body == "") do
                # Retrieve the captured body from the Agent
                Logger.debug(
                  "[HTTP Response] Retrieving body from capture agent PID: #{inspect(final_response.body_capture_result_pid)}"
                )

                storage_result =
                  Agent.get(final_response.body_capture_result_pid, & &1)

                Logger.debug("[HTTP Response] Storage result: #{inspect(storage_result)}")

                body =
                  case storage_result do
                    %{storage_type: :inline_text, content: text_content}
                    when is_binary(text_content) ->
                      Logger.debug(
                        "[HTTP Response] Retrieved inline_text body: #{byte_size(text_content)} bytes"
                      )

                      text_content

                    %{storage_type: :inline_binary, content: binary_content}
                    when is_binary(binary_content) ->
                      Logger.debug(
                        "[HTTP Response] Retrieved inline_binary body: #{byte_size(binary_content)} bytes"
                      )

                      binary_content

                    _ ->
                      Logger.warning(
                        "[HTTP Response] Unknown storage result format: #{inspect(storage_result)}"
                      )

                      ""
                  end

                %{final_response | body: body}
              else
                Logger.debug(
                  "[HTTP Response] Sending response with body directly: #{byte_size(final_response.body || "")} bytes"
                )

                final_response
              end

            Logger.debug(
              "[HTTP Response] Final response body size: #{byte_size(response_to_send.body || "")} bytes"
            )

            # Use response_to_record which already has assertion headers (if applicable)
            # Need to update it with the captured body if we retrieved it from the agent
            final_response_to_send =
              if response_to_send != final_response do
                # Body was retrieved from capture agent, update response_to_record with it
                if assertion_result do
                  add_assertion_result_headers(response_to_send, assertion_result)
                else
                  response_to_send
                end
              else
                # Body is same as final_response, use response_to_record directly
                response_to_record
              end

            send_response_to_client(socket, final_response_to_send)
          end

          # Continue handling more HTTP requests on this connection (HTTP/1.1 keep-alive)
          handle_http_connection_loop(socket, request_data)

        {:error, reason} ->
          response_time = System.monotonic_time(:millisecond) - request_start_time
          Logger.error("Failed to make upstream request: #{inspect(reason)}")

          # Determine appropriate error code based on the error type
          {status_code, status_text} = determine_error_status(reason)
          Logger.debug("Error #{inspect(reason)} mapped to #{status_code} #{status_text}")
          Logger.info("Determined status for error: #{status_code} #{status_text}")

          # Format error body based on Accept header
          {content_type, format} = determine_error_content_type(request_data.headers)
          error_body = format_error_body(status_code, status_text, reason, format)

          # Only record failure if recording is enabled
          if should_record do
            HttpExchangeRecorder.record_failed_exchange_async(
              prepared_request,
              reason,
              response_time,
              status_code,
              error_body,
              content_type
            )
          end

          # Record certificate error if it's an SSL/TLS error
          maybe_record_upstream_certificate_error(reason, request_data, prepared_request)

          send_error_response(socket, status_code, status_text, request_data.headers, reason)

          # Continue handling more HTTP requests even after errors (keep-alive)
          handle_http_connection_loop(socket, request_data)
      end
    end
  end

  # Handle HTTP/1.1 keep-alive connections by reading and processing the next request
  defp handle_http_connection_loop(socket, _request_data) do
    client_ip = get_client_ip(socket)

    # CRITICAL: Reset socket to :http_bin packet mode for HTTP parsing
    # The socket may have been set to :raw mode after reading a request body
    :inet.setopts(socket, [{:packet, :http_bin}, {:packet_size, 65_536}])

    # Try to read the next HTTP request from the socket
    # If the client closed the connection or sent Connection: close, this will fail gracefully
    case read_http_request_from_socket(socket, nil, client_ip) do
      {:ok, next_request_data} ->
        Logger.debug("HTTP keep-alive: received next request on connection")
        # Process the next request (this will recursively call back to this function)
        process_request(socket, next_request_data, nil)

      {:error, :closed} ->
        Logger.debug("HTTP connection closed by client (normal keep-alive termination)")
        close_socket(socket)

      {:error, :timeout} ->
        Logger.debug("HTTP connection timed out waiting for next request")
        close_socket(socket)

      {:error, reason} ->
        Logger.debug("HTTP connection ended: #{inspect(reason)}")
        close_socket(socket)
    end
  end

  defp handle_passthrough_http(socket, request_data, url, auth_info) do
    Logger.info("🔓 PASSTHROUGH HTTP request to ignored host: #{url}")

    # Track HTTP passthrough
    tenant_id = Map.get(auth_info, :tenant_id)
    client_ip = get_client_ip(socket)
    request_start_time = if tenant_id, do: System.monotonic_time(:millisecond), else: nil

    # Extract host and port from URL for tracking
    {host, port} =
      case URI.parse(url) do
        %URI{host: host, port: port} when is_binary(host) -> {host, port || 80}
        _ -> {"unknown", 80}
      end

    # Make upstream request without recording (with tenant isolation)
    tenant_id = Map.get(auth_info, :tenant_id)

    # Enable response streaming for passthrough as well
    case make_upstream_request(request_data, url, tenant_id, client_socket: socket) do
      {:ok, {response, _retry_count}} ->
        # Check if response was actually streamed to client
        # (only true if headers_sent is true, not just if streaming callback was used)
        was_streamed = Map.get(response, :headers_sent, false)
        # Track successful HTTP passthrough
        if tenant_id && request_start_time do
          response_time_ms = System.monotonic_time(:millisecond) - request_start_time

          # Calculate approximate bytes (simplified)
          bytes_sent =
            byte_size(request_data.method <> " " <> url <> " HTTP/1.1\r\n") +
              estimate_headers_size(request_data.headers) +
              byte_size(request_data.body || "")

          bytes_received =
            byte_size("HTTP/1.1 #{response.status}\r\n") +
              estimate_headers_size(response.headers) +
              byte_size(response.body || "")

          # Emit telemetry event for HTTP passthrough
          :telemetry.execute(
            [:reactive_proxy, :passthrough, :http],
            %{
              count: 1,
              response_time_ms: response_time_ms,
              bytes_sent: bytes_sent,
              bytes_received: bytes_received
            },
            %{
              tenant_id: tenant_id,
              host: host,
              port: port,
              client_ip: client_ip,
              timestamp: System.system_time(:millisecond),
              status_code: response.status
            }
          )
        end

        # Apply response transformations if rules were applied
        final_response =
          if tenant_id && request_data[:routing_rules_applied] do
            request_id = request_data[:request_id] || generate_request_id()

            case RoutingRuleEngine.apply_response_transformations(response, request_id, tenant_id) do
              {:ok, transformed_response} ->
                Logger.debug(
                  "Applied response transformations for passthrough request #{request_id}"
                )

                transformed_response

              {:error, reason} ->
                Logger.error("Failed to apply response transformations: #{inspect(reason)}")
                response
            end
          else
            response
          end

        # Send response back to client without recording (unless already streamed)
        if was_streamed do
          Logger.debug(
            "Passthrough response already streamed to client (#{final_response.streamed_bytes} bytes)"
          )
        else
          # For responses that went through streaming setup but weren't actually streamed,
          # we need to retrieve the body from the body_capture_result_pid Agent
          response_to_send =
            if Map.has_key?(final_response, :body_capture_result_pid) &&
                 (is_nil(final_response.body) || final_response.body == "") do
              # Retrieve the captured body from the Agent
              storage_result =
                Agent.get(final_response.body_capture_result_pid, & &1)

              body =
                case storage_result do
                  %{storage_type: :inline_text, content: text_content}
                  when is_binary(text_content) ->
                    text_content

                  %{storage_type: :inline_binary, content: binary_content}
                  when is_binary(binary_content) ->
                    binary_content

                  _ ->
                    ""
                end

              %{final_response | body: body}
            else
              final_response
            end

          send_response_to_client(socket, response_to_send)
        end

        # Continue handling more HTTP requests on this connection (HTTP/1.1 keep-alive)
        handle_http_connection_loop(socket, request_data)

      {:error, reason} ->
        Logger.error("Failed to make passthrough request: #{inspect(reason)}")

        # Track failed HTTP passthrough
        if tenant_id && request_start_time do
          response_time_ms = System.monotonic_time(:millisecond) - request_start_time

          # Emit telemetry event for failed HTTP passthrough
          :telemetry.execute(
            [:reactive_proxy, :passthrough, :http],
            %{
              count: 1,
              response_time_ms: response_time_ms,
              bytes_sent: 0,
              bytes_received: 0
            },
            %{
              tenant_id: tenant_id,
              host: host,
              port: port,
              client_ip: client_ip,
              timestamp: System.system_time(:millisecond),
              status_code: 502
            }
          )
        end

        # Record certificate error if it's an SSL/TLS error
        maybe_record_upstream_certificate_error(reason, request_data, nil)

        send_error_response(socket, 502, "Bad Gateway", request_data.headers, reason)

        # Continue handling more HTTP requests even after errors (keep-alive)
        handle_http_connection_loop(socket, request_data)
    end
  end

  defp handle_websocket_upgrade(socket, request_data) do
    Logger.info("🔌 WebSocket upgrade request detected")

    # Detect if client connected via SSL/TLS
    is_ssl = ssl_socket?(socket)

    # Get tenant_id from auth_info
    auth_info = Map.get(request_data, :auth_info, %{})
    tenant_id = Map.get(auth_info, :tenant_id)
    user_id = Map.get(request_data, :user_id)

    Logger.debug("WebSocket auth_info: #{inspect(auth_info)}")
    Logger.debug("WebSocket tenant_id: #{inspect(tenant_id)}, user_id: #{inspect(user_id)}")

    # Check if WebSocket is enabled for this tenant
    settings = Settings.get_settings(tenant_id)
    websocket_enabled = Map.get(settings, :websocket_enabled, false)

    if websocket_enabled do
      # Build the upstream WebSocket URL
      url = build_websocket_url(request_data, is_ssl)

      Logger.info("WebSocket upgrade to: #{url}")

      # Get client port from socket
      client_port =
        case get_socket_peername(socket) do
          {:ok, {_ip, port}} -> port
          # Default if we can't get the port
          _ -> 8888
        end

      # Record the WebSocket session
      # Convert headers from list of tuples to map
      headers_map =
        if is_list(request_data.headers) do
          Map.new(request_data.headers)
        else
          request_data.headers
        end

      # Parse query parameters from URL
      query_params =
        case URI.parse(url) do
          %URI{query: query} when is_binary(query) ->
            URI.decode_query(query)

          _ ->
            %{}
        end

      session_attrs = %{
        session_id: generate_session_id(),
        tenant_id: tenant_id,
        client_ip: request_data.client_ip,
        client_port: client_port,
        upstream_url: url,
        query_params: query_params,
        upstream_host: extract_host_from_url(url),
        upstream_port: extract_port_from_url(url),
        protocol: if(String.starts_with?(url, "wss"), do: "wss", else: "ws"),
        # Remove status - it's set automatically by the create action
        headers: headers_map,
        metadata: %{
          user_id: user_id,
          auth_info: auth_info
        }
      }

      case ReactiveProxy.Proxy.WebSocketRecorder.record_session(session_attrs) do
        {:ok, session} ->
          # Attempt WebSocket upgrade
          case WebSocketHandler.upgrade_connection(socket, url, request_data.headers) do
            {:ok, ws_session} ->
              Logger.info("✅ WebSocket upgrade successful for session #{session.session_id}")

              # Send 101 Switching Protocols response to client
              response_headers = Map.get(ws_session, :response_headers, [])
              send_websocket_upgrade_response(socket, response_headers)

              # Update session status to connected
              # Convert headers list to map for Ash
              headers_map = Map.new(request_data.headers)

              ReactiveProxy.Proxy.WebSocketRecorder.record_connection(
                session.session_id,
                headers_map
              )

              # Handle the WebSocket connection in the current process
              # (avoids socket ownership transfer issues)
              handle_websocket_connection(socket, ws_session, session)

            {:error, reason} ->
              Logger.error("❌ WebSocket upgrade failed: #{inspect(reason)}")

              send_error_response(
                socket,
                500,
                "WebSocket Upgrade Failed",
                request_data.headers,
                reason
              )
          end

        {:error, reason} ->
          Logger.error("Failed to record WebSocket session: #{inspect(reason)}")
          send_error_response(socket, 500, "Internal Server Error", request_data.headers, reason)
      end
    else
      Logger.warning(
        "[WebSocket] WebSocket support is disabled for tenant #{tenant_id}, rejecting upgrade"
      )

      # Build URL for recording
      url = build_websocket_url(request_data)

      # Record this rejection if recording is enabled
      should_record = should_record_exchange(request_data, tenant_id)

      Logger.debug(
        "[WebSocket] Recording enabled: #{should_record} for tenant #{tenant_id}, will #{if should_record, do: "record", else: "skip"} rejection"
      )

      if should_record do
        Logger.info("[WebSocket] Recording rejected upgrade for #{url}")

        # Broadcast the request
        prepared_request =
          HttpExchangeRecorder.broadcast_request(
            request_data,
            url,
            user_id,
            auth_info,
            nil
          )

        # Record as a failed exchange with 403 status
        error_reason = "WebSocket support is disabled for this tenant"

        HttpExchangeRecorder.record_failed_exchange_async(
          prepared_request,
          error_reason,
          0,
          403,
          error_reason,
          "text/plain"
        )

        Logger.info("[WebSocket] Rejected upgrade recorded to database")
      end

      response = """
      HTTP/1.1 403 Forbidden\r
      Content-Type: text/plain\r
      Content-Length: 49\r
      Connection: close\r
      \r
      WebSocket support is disabled for this tenant.
      """

      send_to_socket(socket, response)
      close_socket(socket)
      :ok
    end
  end

  defp send_websocket_upgrade_response(socket, headers) do
    # Build the 101 Switching Protocols response
    response = "HTTP/1.1 101 Switching Protocols\r\n"

    # Add the response headers
    header_lines = Enum.map_join(headers, "\r\n", fn {name, value} -> "#{name}: #{value}" end)

    full_response = response <> header_lines <> "\r\n\r\n"

    send_to_socket(socket, full_response)
  end

  defp handle_websocket_connection(client_socket, ws_session, session) do
    Logger.info("Managing WebSocket connection for session #{session.session_id}")

    # Get the upstream socket from Mint connection
    upstream_socket = Mint.HTTP.get_socket(ws_session.upstream_conn)
    Logger.debug("[WS #{session.session_id}] Got upstream socket: #{inspect(upstream_socket)}")

    # Set upstream socket to active mode (handle both TCP and SSL)
    case upstream_socket do
      {:sslsocket, _, _} ->
        :ssl.setopts(upstream_socket, [{:active, true}, {:packet, :raw}])

      port when is_port(port) ->
        :inet.setopts(upstream_socket, [{:active, true}, {:packet, :raw}])
    end

    # Set client socket to active mode (handle both TCP and SSL)
    case client_socket do
      {:sslsocket, _, _} ->
        :ssl.setopts(client_socket, [{:packet, :raw}, {:active, true}])

      port when is_port(port) ->
        :inet.setopts(client_socket, [{:packet, :raw}, {:active, true}])
    end

    Logger.debug(
      "WebSocket connection established - parsing and recording frames bidirectionally"
    )

    # Main WebSocket loop - parse frames and record traffic
    websocket_loop(client_socket, upstream_socket, ws_session, session.session_id)
  end

  defp websocket_loop(client_socket, upstream_socket, ws_session, session_id) do
    # WebSocket frame parsing and recording loop
    # Parse frames in both directions and record traffic
    Logger.debug(
      "[WS #{session_id}] Loop waiting for messages... client=#{inspect(client_socket)}, upstream=#{inspect(upstream_socket)}"
    )

    receive do
      {tag, ^client_socket, data} when tag in [:tcp, :ssl] ->
        # Received raw bytes from client
        Logger.debug("[WS #{session_id}] Client -> Upstream: #{byte_size(data)} bytes")

        # Decode frames for recording purposes ONLY
        case Mint.WebSocket.decode(ws_session.websocket, data) do
          {:ok, websocket, frames} ->
            # Record the frames
            Enum.each(frames, fn frame ->
              case frame do
                {:text, payload} ->
                  WebSocketRecorder.record_message(session_id, :client_to_server, :text, payload)

                {:binary, payload} ->
                  WebSocketRecorder.record_message(
                    session_id,
                    :client_to_server,
                    :binary,
                    payload
                  )

                {:close, code, reason} ->
                  Logger.info("[WS #{session_id}] Client sent close frame: code=#{code}")
                  WebSocketHandler.close_connection(ws_session, code, reason)
                  close_socket(client_socket)

                {:ping, payload} ->
                  WebSocketRecorder.record_message(session_id, :client_to_server, :ping, payload)

                {:pong, payload} ->
                  WebSocketRecorder.record_message(session_id, :client_to_server, :pong, payload)

                _ ->
                  :ok
              end
            end)

            # Forward the RAW bytes unchanged to upstream (client-to-server frames are masked)
            upstream_socket = Mint.HTTP.get_socket(ws_session.upstream_conn)
            send_to_socket(upstream_socket, data)

            # Continue loop with updated websocket state
            updated_session = %{ws_session | websocket: websocket}
            websocket_loop(client_socket, upstream_socket, updated_session, session_id)

          {:error, _websocket, reason} ->
            Logger.error("[WS #{session_id}] Error decoding client data: #{inspect(reason)}")
            WebSocketHandler.close_connection(ws_session, 1002, "Protocol Error")
            close_socket(client_socket)
        end

      {tag, ^upstream_socket, data} when tag in [:tcp, :ssl] ->
        # Received raw bytes from upstream
        Logger.debug("[WS #{session_id}] Upstream -> Client: #{byte_size(data)} bytes")

        # Decode frames for recording purposes ONLY
        case Mint.WebSocket.decode(ws_session.websocket, data) do
          {:ok, websocket, frames} ->
            # Record the frames
            Enum.each(frames, fn frame ->
              case frame do
                {:text, payload} ->
                  WebSocketRecorder.record_message(session_id, :server_to_client, :text, payload)

                {:binary, payload} ->
                  WebSocketRecorder.record_message(
                    session_id,
                    :server_to_client,
                    :binary,
                    payload
                  )

                {:close, code, reason} ->
                  Logger.info("[WS #{session_id}] Upstream sent close frame: code=#{code}")
                  WebSocketHandler.close_connection(ws_session, code, reason)
                  close_socket(client_socket)

                {:ping, payload} ->
                  WebSocketRecorder.record_message(session_id, :server_to_client, :ping, payload)

                {:pong, payload} ->
                  WebSocketRecorder.record_message(session_id, :server_to_client, :pong, payload)

                _ ->
                  :ok
              end
            end)

            # Forward the RAW bytes unchanged to client (server-to-client frames are unmasked)
            send_to_socket(client_socket, data)

            # Continue loop with updated websocket state
            updated_session = %{ws_session | websocket: websocket}
            websocket_loop(client_socket, upstream_socket, updated_session, session_id)

          {:error, _websocket, reason} ->
            Logger.error("[WS #{session_id}] Error decoding upstream data: #{inspect(reason)}")
            WebSocketHandler.close_connection(ws_session, 1002, "Protocol Error")
            close_socket(client_socket)
        end

      {tag, socket} when tag in [:tcp_closed, :ssl_closed] ->
        Logger.info(
          "[WS #{session_id}] WebSocket connection closed by #{if socket == client_socket, do: "client", else: "upstream"}"
        )

        WebSocketHandler.close_connection(ws_session, 1001, "Connection Closed")
        close_socket(client_socket)

      {tag, socket, reason} when tag in [:tcp_error, :ssl_error] ->
        Logger.error(
          "[WS #{session_id}] WebSocket error on #{if socket == client_socket, do: "client", else: "upstream"}: #{inspect(reason)}"
        )

        WebSocketHandler.close_connection(ws_session, 1002, "Connection Error")
        close_socket(client_socket)

      msg ->
        Logger.warning("[WS #{session_id}] Unexpected message in WebSocket loop: #{inspect(msg)}")
        websocket_loop(client_socket, upstream_socket, ws_session, session_id)
    end
  end

  defp build_websocket_url(request_data, is_ssl \\ false) do
    # Convert HTTP URL to WebSocket URL
    url = build_url(request_data, is_ssl)

    cond do
      String.starts_with?(url, "https://") ->
        String.replace_prefix(url, "https://", "wss://")

      String.starts_with?(url, "http://") ->
        String.replace_prefix(url, "http://", "ws://")

      true ->
        url
    end
  end

  defp extract_port_from_url(url) do
    case URI.parse(url) do
      %URI{port: port} when port != nil -> port
      %URI{scheme: "wss"} -> 443
      %URI{scheme: "ws"} -> 80
      %URI{scheme: "https"} -> 443
      %URI{scheme: "http"} -> 80
      _ -> 80
    end
  end

  defp send_to_socket(socket, data) when is_port(socket) do
    :gen_tcp.send(socket, data)
  end

  defp send_to_socket(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    :ssl.send(socket, data)
  end

  defp close_socket(socket) when is_port(socket) do
    :gen_tcp.close(socket)
  end

  defp close_socket(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    :ssl.close(socket)
  end

  # Get peername from either TCP or SSL socket
  defp get_socket_peername(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    :ssl.peername(socket)
  end

  defp get_socket_peername(socket) do
    :inet.peername(socket)
  end

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  defp build_url(request_data, is_ssl \\ false) do
    case request_data.uri do
      {:absoluteURI, scheme, host, port, path} ->
        port_str = if port == :undefined, do: "", else: ":#{port}"
        "#{scheme}://#{host}#{port_str}#{path}"

      {:abs_path, path} ->
        host = get_header_value(request_data.headers, "Host") || "localhost"
        # Use https:// if client connected via SSL, otherwise http://
        scheme = if is_ssl, do: "https", else: "http"
        "#{scheme}://#{host}#{path}"

      # Handle CONNECT request tuple format
      {:scheme, host, port} ->
        "https://#{host}:#{port}"

      # Handle 3-tuple with different first element
      {_first, host, port} when is_binary(host) ->
        "https://#{host}:#{port}"

      other ->
        # For proxy requests, the URI is typically the full URL as a string
        uri_str = to_string(other)

        if String.starts_with?(uri_str, "http") do
          uri_str
        else
          host = get_header_value(request_data.headers, "Host") || "localhost"
          # Use https:// if client connected via SSL, otherwise http://
          scheme = if is_ssl, do: "https", else: "http"
          "#{scheme}://#{host}#{uri_str}"
        end
    end
  end

  defp make_upstream_request(request_data, url, tenant_id, opts) do
    client_socket = Keyword.get(opts, :client_socket)

    # Headers can be either a map (HTTP/1) or list of tuples (HTTP/2)
    headers =
      if is_map(request_data.headers),
        do: Map.to_list(request_data.headers),
        else: request_data.headers

    # Check if body is streaming (both old 3-tuple and new 5-tuple formats)
    is_streaming = is_tuple(request_data.body) and elem(request_data.body, 0) == :stream

    # Remove hop-by-hop headers, Transfer-Encoding, and Expect
    # Also remove Content-Length (we'll add it back for buffered bodies only)
    # Remove Expect: 100-continue since we handle body streaming ourselves
    headers =
      Enum.reject(headers, fn {key, _value} ->
        String.downcase(key) in [
          "connection",
          "proxy-connection",
          "upgrade",
          "te",
          "transfer-encoding",
          "content-length",
          "expect"
        ]
      end)

    # Add Content-Length header ONLY for buffered bodies
    # For streaming bodies, Mint will use chunked transfer encoding
    headers =
      if !is_streaming && request_data.body && request_data.body != "" do
        body_size = byte_size(request_data.body)
        [{"content-length", Integer.to_string(body_size)} | headers]
      else
        headers
      end

    _options = [
      body: request_data.body,
      headers: headers,
      # Timeout for receiving response from upstream
      receive_timeout: get_timeout(:upstream_response, 600_000),
      # Use simple retry with logging
      retry: :safe_transient,
      max_retries: 0,
      # 1 second delay
      retry_delay: 1000,
      # Log retries so we can see them
      retry_log_level: :info,
      # Disable automatic decompression - pass compressed responses through as-is
      # The client already told us what encodings it accepts via Accept-Encoding header
      decode_body: false,
      # IMPORTANT: Don't follow redirects - pass them back to the client
      # As a proxy, we should let the client decide whether to follow redirects
      redirect: false,
      # Disable SSL verification for upstream requests (MITM proxy behavior)
      connect_options: [
        transport_opts: [
          verify: :verify_none,
          versions: [:"tlsv1.2", :"tlsv1.3"]
        ]
      ]
    ]

    method = String.downcase(request_data.method)

    # Extract rule overrides if available
    rule_overrides = Map.get(request_data, :rule_overrides, %{})

    # Build options with rule overrides taking precedence
    opts = [
      tenant_id: tenant_id || "default",
      timeout: rule_overrides[:timeout_ms] || get_timeout(:upstream_response, 600_000),
      follow_redirects: false,
      decode_body: false
    ]

    # Add optional overrides only if present
    opts =
      opts
      |> maybe_add_override(:retry_policy, rule_overrides[:retry_policy])
      |> maybe_add_override(:protocol_preference, rule_overrides[:protocol_preference])

    # Convert streaming body to generator function if needed
    body =
      case request_data.body do
        {:stream, size_or_chunked, socket, collector, result_pid} ->
          # Streaming with body capture - convert marker to generator function
          Logger.debug(
            "Converting streaming marker to generator (size: #{inspect(size_or_chunked)})"
          )

          create_body_stream_function(socket, size_or_chunked, collector, result_pid)

        regular_body ->
          regular_body
      end

    # Setup response streaming callback if client_socket provided
    # This will stream large/chunked responses directly to client
    {opts, streaming_state} =
      if client_socket do
        # Parse host from URL for domain-based whitelisting
        request_host = extract_host_from_url(url)

        # Generate unique record ID for response body collection
        record_id = Ecto.UUID.generate()

        # Get tenant's large payload domain configuration
        save_large_payload_domains = get_tenant_large_payload_domains(tenant_id)

        # Start response body collector
        collector_opts = [
          tenant_id: tenant_id,
          request_host: request_host,
          save_large_payload_domains: save_large_payload_domains
        ]

        collector =
          ReactiveProxy.StreamingBodyCollector.start_collection(record_id, collector_opts)

        # Create Agent to hold storage result after streaming completes
        {:ok, result_pid} = Agent.start_link(fn -> nil end)

        # Create streaming state to track headers and streaming status
        streaming_state = %{
          socket: client_socket,
          headers_sent: false,
          bytes_received: 0,
          status: nil,
          response_headers: [],
          collector: collector,
          result_pid: result_pid
        }

        # Create callback that streams response chunks
        # Capture target PID before creating callback to ensure messages go to correct process
        target_pid = self()

        callback = fn message ->
          send(target_pid, {:streaming_response, message})
          :ok
        end

        {Keyword.put(opts, :response_callback, callback), streaming_state}
      else
        {opts, nil}
      end

    # Use the adapter to switch between Req and Mint with tenant isolation
    result =
      case ReactiveProxy.Proxy.HttpClientAdapter.request(
             String.to_atom(method),
             url,
             headers,
             body,
             opts
           ) do
        {:ok, %Req.Response{} = response} ->
          # If we were streaming, collect the chunks
          final_response =
            if streaming_state do
              # Process any queued streaming messages
              {final_state, chunks_count} = process_streaming_messages(streaming_state, response)

              Logger.debug(
                "Response streaming complete: #{final_state.bytes_received} bytes in #{chunks_count} chunks"
              )

              # For buffered responses (headers_sent=false), we need to reconstruct the body
              # because Req empties response.body when using response_callback
              response_with_body =
                if final_state.headers_sent do
                  # Response was streamed to client, body already sent
                  response
                else
                  # Response was buffered, need to get body from collector
                  case Agent.get(final_state.result_pid, & &1) do
                    %{content: content} when is_binary(content) ->
                      Map.put(response, :body, content)

                    _ ->
                      # Collector didn't capture content, leave body as-is
                      response
                  end
                end

              # Return response with metadata
              # Include result_pid so HttpExchangeRecorder can retrieve the captured body
              # Include headers_sent to indicate if response was actually sent during streaming
              response_with_body
              |> Map.put(:streamed_bytes, final_state.bytes_received)
              |> Map.put(:body_capture_result_pid, final_state.result_pid)
              |> Map.put(:headers_sent, final_state.headers_sent)
            else
              response
            end

          # Extract retry_count from response private metadata
          retry_count = get_in(final_response.private, [:retry_count]) || 0
          {:ok, {final_response, retry_count}}

        {:error, reason} ->
          {:error, reason}
      end

    result
  end

  # Process streaming response messages
  defp process_streaming_messages(state, response) do
    process_streaming_loop(state, response, 0)
  end

  defp process_streaming_loop(state, response, chunks_count) do
    receive do
      {:streaming_response, {:headers, headers}} ->
        Logger.debug("Received response headers via streaming callback")

        # Extract content-type and content-length from headers for collector
        content_type = get_content_type(headers)
        content_length = get_content_length(headers)

        # Update collector with content-type and expected size
        updated_collector =
          state.collector
          |> Map.put(:content_type, content_type)
          |> Map.put(:expected_size, content_length)

        # Send status line and headers with chunked encoding if this is a large/chunked response
        new_state =
          if should_stream_response?(headers) do
            Logger.info(
              "Streaming response (chunked or large), sending headers with Transfer-Encoding: chunked"
            )

            send_streaming_response_headers(state.socket, response.status, headers)

            %{
              state
              | headers_sent: true,
                response_headers: headers,
                collector: updated_collector
            }
          else
            %{state | response_headers: headers, collector: updated_collector}
          end

        process_streaming_loop(new_state, response, chunks_count)

      {:streaming_response, {:data, chunk}} ->
        # Add chunk to collector for body capture
        updated_collector =
          case ReactiveProxy.StreamingBodyCollector.add_chunk(state.collector, chunk) do
            {:ok, updated_collector} ->
              updated_collector

            {:stop_collecting, reason, partial_collector} ->
              Logger.info(
                "[RESPONSE STREAMING] Stopped collecting response body: #{inspect(reason)}"
              )

              partial_collector

            {:error, reason} ->
              Logger.error(
                "[RESPONSE STREAMING] Error adding chunk to collector: #{inspect(reason)}"
              )

              state.collector
          end

        # Stream chunk to client if headers were sent (streaming mode)
        new_state =
          if state.headers_sent do
            send_chunked_data(state.socket, chunk)

            %{
              state
              | bytes_received: state.bytes_received + byte_size(chunk),
                collector: updated_collector
            }
          else
            # Buffering mode - chunks will be in response.body
            %{
              state
              | bytes_received: state.bytes_received + byte_size(chunk),
                collector: updated_collector
            }
          end

        process_streaming_loop(new_state, response, chunks_count + 1)
    after
      0 ->
        # No more messages in mailbox, streaming complete
        if state.headers_sent do
          # Send final chunk to signal end
          send_chunked_terminator(state.socket)
        end

        # Update collector's expected_size with total bytes received
        # This ensures we record the actual response size, not just what we captured
        updated_collector = %{state.collector | expected_size: state.bytes_received}

        # Finalize collector and store result in Agent
        finalize_and_store_response_body(updated_collector, state.result_pid)

        {state, chunks_count}
    end
  end

  # Finalize response body collector and store result in Agent
  defp finalize_and_store_response_body(collector, result_pid) do
    case ReactiveProxy.StreamingBodyCollector.finalize(collector) do
      {:ok, storage_result} ->
        # Store result in Agent for later retrieval by HttpExchangeRecorder
        Agent.update(result_pid, fn _ -> storage_result end)

      {:error, reason} ->
        Logger.error("[RESPONSE STREAMING] Failed to finalize collector: #{inspect(reason)}")
        # Store nil to indicate failure
        Agent.update(result_pid, fn _ -> nil end)
    end
  end

  # Send response headers with Transfer-Encoding: chunked
  defp send_streaming_response_headers(socket, status, headers) do
    # Send status line
    status_line = "HTTP/1.1 #{status} #{get_status_text(status)}\r\n"
    send_to_socket(socket, status_line)

    # Filter headers and add Transfer-Encoding: chunked
    filtered_headers =
      headers
      |> Enum.reject(fn {key, _values} ->
        # Remove headers we'll set ourselves
        String.downcase(key) in [
          "transfer-encoding",
          "content-length",
          "connection",
          "keep-alive",
          "proxy-authenticate",
          "proxy-authorization",
          "trailer",
          "upgrade",
          "proxy-connection"
        ]
      end)

    # Send filtered headers
    Enum.each(filtered_headers, fn {key, values} ->
      Enum.each(List.wrap(values), fn value ->
        header_line = "#{key}: #{value}\r\n"
        send_to_socket(socket, header_line)
      end)
    end)

    # Add Transfer-Encoding: chunked
    send_to_socket(socket, "Transfer-Encoding: chunked\r\n")

    # Add Connection: keep-alive to enable HTTP keep-alive
    send_to_socket(socket, "Connection: keep-alive\r\n")

    # End headers
    send_to_socket(socket, "\r\n")
  end

  # Send a data chunk in chunked transfer encoding format
  defp send_chunked_data(socket, data) do
    chunk_size = byte_size(data)

    # Format: <size in hex>\r\n<data>\r\n
    # Use iolist to avoid copying data into a single binary
    chunk = [Integer.to_string(chunk_size, 16), "\r\n", data, "\r\n"]
    send_to_socket(socket, chunk)
  end

  # Send final 0-size chunk to signal end of chunked response
  defp send_chunked_terminator(socket) do
    send_to_socket(socket, "0\r\n\r\n")
  end

  defp send_response_to_client(socket, %Req.Response{} = response) do
    # Send status line
    status_line = "HTTP/1.1 #{response.status} #{get_status_text(response.status)}\r\n"
    send_to_socket(socket, status_line)

    # Prepare body
    body_binary =
      if response.body do
        case response.body do
          binary when is_binary(binary) -> binary
          other -> Jason.encode!(other)
        end
      else
        ""
      end

    # Filter headers and add Content-Length
    filtered_headers =
      response.headers
      |> Enum.reject(fn {key, _values} ->
        # Remove hop-by-hop headers and headers we'll set ourselves
        # Keep content-encoding since we're passing compressed body through
        String.downcase(key) in [
          # We're not using chunked encoding
          "transfer-encoding",
          # We'll add our own calculated length
          "content-length",
          # Connection-specific, shouldn't be forwarded
          "connection",
          # Connection-specific settings
          "keep-alive",
          # Proxy-specific authentication
          "proxy-authenticate",
          # Contains proxy credentials
          "proxy-authorization",
          # Related to chunked encoding
          "trailer",
          # Connection upgrade negotiation
          "upgrade",
          # Old HTTP/1.0 proxy header
          "proxy-connection"
        ]
      end)

    # Send filtered headers
    Enum.each(filtered_headers, fn {key, values} when is_list(values) ->
      Enum.each(values, fn value ->
        header_line = "#{key}: #{value}\r\n"
        send_to_socket(socket, header_line)
      end)
    end)

    # Add Content-Length header
    content_length_line = "Content-Length: #{byte_size(body_binary)}\r\n"
    send_to_socket(socket, content_length_line)

    # Add Connection: keep-alive to enable HTTP keep-alive on client connection
    # This tells the client they can reuse the connection for subsequent requests
    send_to_socket(socket, "Connection: keep-alive\r\n")

    # End headers
    send_to_socket(socket, "\r\n")

    # Send body
    if byte_size(body_binary) > 0 do
      send_to_socket(socket, body_binary)
    end
  end

  # Helper to determine if a response should be streamed
  defp should_stream_response?(headers) do
    # Check for Transfer-Encoding: chunked
    chunked? =
      Enum.any?(headers, fn {key, values} ->
        String.downcase(key) == "transfer-encoding" &&
          Enum.any?(List.wrap(values), fn v -> String.downcase(v) =~ "chunked" end)
      end)

    # Check for large Content-Length (>= 64KB threshold)
    # This matches the StreamingBodyCollector's inline_threshold to ensure
    # responses larger than what we can store inline are streamed to the client
    large_content? =
      Enum.any?(headers, fn {key, values} ->
        if String.downcase(key) == "content-length" do
          case List.wrap(values) do
            [value | _] ->
              case Integer.parse(value) do
                # 64KB - matches StreamingBodyCollector.inline_threshold
                {size, _} -> size >= 65_536
                :error -> false
              end

            _ ->
              false
          end
        else
          false
        end
      end)

    chunked? || large_content?
  end

  # Legacy function for backward compatibility
  defp send_error_response(socket, status_code, status_text) do
    send_error_response(socket, status_code, status_text, %{})
  end

  # New function with headers support
  defp send_error_response(socket, status_code, status_text, headers) do
    send_error_response(socket, status_code, status_text, headers, nil)
  end

  # Full function with error details
  defp send_error_response(socket, status_code, status_text, headers, error_reason) do
    # Send detailed error body for client and server errors that we handle
    detailed_error_codes = [400, 413, 414, 431, 408, 502, 504, 507]

    if error_reason && status_code in detailed_error_codes do
      # Format error body based on Accept header
      {content_type, format} = determine_error_content_type(headers)
      body = format_error_body(status_code, status_text, error_reason, format)
      body_size = byte_size(body)

      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Type: #{content_type}; charset=utf-8\r\n" <>
          "Content-Length: #{body_size}\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n" <>
          body

      send_to_socket(socket, response)
    else
      # No error details or unsupported code, send empty response
      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Length: 0\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n"

      send_to_socket(socket, response)
    end
  end

  defp tunnel_data(client_socket, upstream_socket, tenant_id, host) do
    parent = self()

    # Create shared ETS table for byte tracking (unique per tunnel)
    stats_table = :ets.new(:tunnel_stats, [:set, :public])
    :ets.insert(stats_table, {:bytes_sent, 0})
    :ets.insert(stats_table, {:bytes_received, 0})

    pid1 =
      spawn_link(fn ->
        tunnel_loop(
          client_socket,
          upstream_socket,
          parent,
          :client_to_upstream,
          stats_table,
          :bytes_sent
        )
      end)

    pid2 =
      spawn_link(fn ->
        tunnel_loop(
          upstream_socket,
          client_socket,
          parent,
          :upstream_to_client,
          stats_table,
          :bytes_received
        )
      end)

    # Wait for one of the tunnels to close
    result =
      receive do
        {:tunnel_closed, _direction, _reason} ->
          # Get final byte counts before cleanup
          [{:bytes_sent, bytes_sent}] = :ets.lookup(stats_table, :bytes_sent)
          [{:bytes_received, bytes_received}] = :ets.lookup(stats_table, :bytes_received)

          # Track bytes if we have tenant_id and host
          if tenant_id && host && (bytes_sent > 0 || bytes_received > 0) do
            PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
              type: :https_passthrough,
              host: host,
              bytes_sent: bytes_sent,
              bytes_received: bytes_received
            })
          end

          # Close both sockets
          :gen_tcp.close(client_socket)
          :gen_tcp.close(upstream_socket)
          :ets.delete(stats_table)
          :ok
      after
        # 5 minute timeout
        300_000 ->
          Process.exit(pid1, :kill)
          Process.exit(pid2, :kill)
          :gen_tcp.close(client_socket)
          :gen_tcp.close(upstream_socket)
          :ets.delete(stats_table)
          :timeout
      end

    result
  end

  defp tunnel_loop(from_socket, to_socket, parent, direction, stats_table, stats_key) do
    # Use upstream timeout for tunnel idle to match long-running requests
    # Previously 30s caused failures for long HTTPS requests through CONNECT
    tunnel_timeout = get_timeout(:tunnel_idle, 600_000)

    case :gen_tcp.recv(from_socket, 0, tunnel_timeout) do
      {:ok, data} ->
        # Track bytes
        byte_size = byte_size(data)
        :ets.update_counter(stats_table, stats_key, byte_size)

        case :gen_tcp.send(to_socket, data) do
          :ok ->
            tunnel_loop(from_socket, to_socket, parent, direction, stats_table, stats_key)

          {:error, reason} ->
            Logger.debug("Tunnel send failed (#{direction}): #{inspect(reason)}")
            send(parent, {:tunnel_closed, direction, reason})
        end

      {:error, reason} ->
        Logger.debug("Tunnel recv failed (#{direction}): #{inspect(reason)}")
        send(parent, {:tunnel_closed, direction, reason})
    end
  end

  # UNUSED:   defp record_request(request_data, url, user_id \\ nil, auth_info \\ %{}) do
  # UNUSED:     # Extract query parameters from URL and get clean URL
  # UNUSED:     {query_params, clean_url} = extract_query_params_and_clean_url(url)
  # UNUSED:
  # UNUSED:     # Apply redaction to headers and query params before storage
  # UNUSED:     redacted_headers = ReactiveProxy.DataRedactor.redact_headers(request_data.headers)
  # UNUSED:     redacted_query_params = ReactiveProxy.DataRedactor.redact_query_params(query_params)
  # UNUSED:
  # UNUSED:     # Create a unique record ID for body storage
  # UNUSED:     record_id = Ecto.UUID.generate()
  # UNUSED:
  # UNUSED:     # Handle body storage using the new system
  # UNUSED:     body_storage_result =
  # UNUSED:       case request_data.body do
  # UNUSED:         nil ->
  # UNUSED:           create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:         "" ->
  # UNUSED:           create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:         body when is_binary(body) ->
  # UNUSED:           # Apply redaction to body before storage
  # UNUSED:           redacted_body = ReactiveProxy.DataRedactor.redact_body(body)
  # UNUSED:
  # UNUSED:           content_type =
  # UNUSED:             ReactiveProxy.ContentTypeDetector.detect_content_type(redacted_headers, redacted_body)
  # UNUSED:
  # UNUSED:           ReactiveProxy.BodyStorage.store_body(
  # UNUSED:             redacted_body,
  # UNUSED:             content_type,
  # UNUSED:             record_id,
  # UNUSED:             redacted_headers
  # UNUSED:           )
  # UNUSED:
  # UNUSED:         other ->
  # UNUSED:           # Convert other types to string
  # UNUSED:           body_string = inspect(other)
  # UNUSED:           ReactiveProxy.BodyStorage.store_body(body_string, "text/plain", record_id, %{})
  # UNUSED:       end
  # UNUSED:
  # UNUSED:     attrs =
  # UNUSED:       case body_storage_result do
  # UNUSED:         {:ok, storage_result} ->
  # UNUSED:           storage_attrs = convert_storage_result_to_db_attrs(storage_result)
  # UNUSED:
  # UNUSED:           %{
  # UNUSED:             method: request_data.method,
  # UNUSED:             url: clean_url,
  # UNUSED:             headers: redacted_headers,
  # UNUSED:             query_params: redacted_query_params,
  # UNUSED:             client_ip: request_data.client_ip,
  # UNUSED:             user_agent: Map.get(redacted_headers, "User-Agent"),
  # UNUSED:             requested_at: DateTime.utc_now(),
  # UNUSED:             user_id: user_id,
  # UNUSED:             auth_method: Map.get(auth_info, :method),
  # UNUSED:             auth_ip: Map.get(auth_info, :ip)
  # UNUSED:           }
  # UNUSED:           |> Map.merge(storage_attrs)
  # UNUSED:
  # UNUSED:         {:error, reason} ->
  # UNUSED:           # Fallback to empty body if storage fails
  # UNUSED:           Logger.error("Body storage failed for request: #{inspect(reason)}")
  # UNUSED:
  # UNUSED:           %{
  # UNUSED:             method: request_data.method,
  # UNUSED:             url: clean_url,
  # UNUSED:             headers: redacted_headers,
  # UNUSED:             query_params: redacted_query_params,
  # UNUSED:             text_body: "[Body storage error: #{inspect(reason)}]",
  # UNUSED:             binary_body: nil,
  # UNUSED:             body_file_path: nil,
  # UNUSED:             content_type: "text/plain",
  # UNUSED:             body_size: 0,
  # UNUSED:             storage_type: :inline_text,
  # UNUSED:             is_truncated: false,
  # UNUSED:             client_ip: request_data.client_ip,
  # UNUSED:             user_agent: Map.get(request_data.headers, "User-Agent"),
  # UNUSED:             requested_at: DateTime.utc_now(),
  # UNUSED:             user_id: user_id,
  # UNUSED:             auth_method: Map.get(auth_info, :method),
  # UNUSED:             auth_ip: Map.get(auth_info, :ip)
  # UNUSED:           }
  # UNUSED:       end
  # UNUSED:
  # UNUSED:     case ReactiveProxy.Proxy.HttpExchange.create(attrs) do
  # UNUSED:       {:ok, request} ->
  # UNUSED:         # Broadcast only the fields needed for table display
  # UNUSED:         # Avoid broadcasting the full request to prevent association loading
  # UNUSED:         request_for_broadcast = %{
  # UNUSED:           id: request.id,
  # UNUSED:           method: request.method,
  # UNUSED:           url: request.url,
  # UNUSED:           requested_at: request.requested_at,
  # UNUSED:           body_size: Map.get(request, :body_size, 0),
  # UNUSED:           storage_type: Map.get(request, :storage_type),
  # UNUSED:           is_truncated: Map.get(request, :is_truncated, false)
  # UNUSED:         }
  # UNUSED:
  # UNUSED:         Phoenix.PubSub.broadcast(
  # UNUSED:           ReactiveProxy.PubSub,
  # UNUSED:           "proxy:requests",
  # UNUSED:           {:new_request, request_for_broadcast}
  # UNUSED:         )
  # UNUSED:
  # UNUSED:         {:ok, request}
  # UNUSED:
  # UNUSED:       error ->
  # UNUSED:         error
  # UNUSED:     end
  # UNUSED:   end

  # UNUSED:   defp record_failed_response_async(
  # UNUSED:          request_id,
  # UNUSED:          request_data,
  # UNUSED:          error_reason,
  # UNUSED:          response_time_ms,
  # UNUSED:          user_id \\ nil,
  # UNUSED:          formatted_body \\ nil,
  # UNUSED:          content_type \\ nil,
  # UNUSED:          status_code \\ nil
  # UNUSED:        ) do
  # UNUSED:     Task.start(fn ->
  # UNUSED:       try do
  # UNUSED:         # Create a unique record ID for body storage
  # UNUSED:         record_id = Ecto.UUID.generate()
  # UNUSED:
  # UNUSED:         # Use the formatted body if provided, otherwise fall back to plain text
  # UNUSED:         {body_to_store, content_type_to_store} =
  # UNUSED:           if formatted_body && content_type do
  # UNUSED:             {formatted_body, content_type}
  # UNUSED:           else
  # UNUSED:             # Fallback to plain text error message
  # UNUSED:             formatted_reason = format_error_reason(error_reason)
  # UNUSED:
  # UNUSED:             error_message = """
  # UNUSED:             Bad Gateway
  # UNUSED:
  # UNUSED:             The proxy server encountered an error while processing your request.
  # UNUSED:
  # UNUSED:             #{formatted_reason}
  # UNUSED:             """
  # UNUSED:
  # UNUSED:             {error_message, "text/plain"}
  # UNUSED:           end
  # UNUSED:
  # UNUSED:         # Store error message using new body storage system
  # UNUSED:         {:ok, storage_result} =
  # UNUSED:           ReactiveProxy.BodyStorage.store_body(body_to_store, content_type_to_store, record_id, %{})
  # UNUSED:
  # UNUSED:         storage_attrs = convert_storage_result_to_db_attrs(storage_result)
  # UNUSED:
  # UNUSED:         attrs =
  # UNUSED:           %{
  # UNUSED:             request_id: request_id,
  # UNUSED:             # Use provided status code or default to 502 Bad Gateway
  # UNUSED:             status_code: status_code || 502,
  # UNUSED:             headers: %{"x-proxy-error" => "upstream_connection_failed"},
  # UNUSED:             response_time_ms: response_time_ms,
  # UNUSED:             # Assume max retries were attempted
  # UNUSED:             retry_count: 0,
  # UNUSED:             responded_at: DateTime.utc_now()
  # UNUSED:           }
  # UNUSED:           |> Map.merge(storage_attrs)
  # UNUSED:
  # UNUSED:         case ReactiveProxy.Proxy.ProxyResponse.create(attrs) do
  # UNUSED:           {:ok, response} ->
  # UNUSED:             Logger.debug("Failed response recorded successfully: #{response.id}")
  # UNUSED:
  # UNUSED:             # Broadcast the failed response with request data to update the UI
  # UNUSED:             Phoenix.PubSub.broadcast(
  # UNUSED:               ReactiveProxy.PubSub,
  # UNUSED:               "proxy:responses",
  # UNUSED:               {:new_response, request_id, request_data, response, user_id}
  # UNUSED:             )
  # UNUSED:
  # UNUSED:           {:error, reason} ->
  # UNUSED:             Logger.error("Failed to record failed response: #{inspect(reason)}")
  # UNUSED:         end
  # UNUSED:       rescue
  # UNUSED:         error ->
  # UNUSED:           Logger.error("Error in record_failed_response_async: #{inspect(error)}")
  # UNUSED:       end
  # UNUSED:     end)
  # UNUSED:   end

  # UNUSED:   defp record_response_async(
  # UNUSED:          request_id,
  # UNUSED:          request_data,
  # UNUSED:          response,
  # UNUSED:          response_time_ms,
  # UNUSED:          retry_count,
  # UNUSED:          user_id \\ nil
  # UNUSED:        ) do
  # UNUSED:     Task.start(fn ->
  # UNUSED:       try do
  # UNUSED:         # Create a unique record ID for body storage
  # UNUSED:         record_id = Ecto.UUID.generate()
  # UNUSED:
  # UNUSED:         # Normalize headers - keep Set-Cookie headers as separate entries
  # UNUSED:         normalized_headers =
  # UNUSED:           Map.new(response.headers, fn
  # UNUSED:             {"set-cookie", values} when is_list(values) ->
  # UNUSED:               # For Set-Cookie, keep as list - each cookie must be a separate header
  # UNUSED:               {"set-cookie", values}
  # UNUSED:
  # UNUSED:             {key, value} when is_list(value) ->
  # UNUSED:               # For other headers, join with comma (standard HTTP header combining)
  # UNUSED:               {key, Enum.join(value, ", ")}
  # UNUSED:
  # UNUSED:             {key, value} ->
  # UNUSED:               {key, to_string(value)}
  # UNUSED:           end)
  # UNUSED:
  # UNUSED:         # Apply redaction to headers before storage
  # UNUSED:         redacted_headers = ReactiveProxy.DataRedactor.redact_headers(normalized_headers)
  # UNUSED:
  # UNUSED:         # Handle body storage using the new system
  # UNUSED:         body_storage_result =
  # UNUSED:           case response.body do
  # UNUSED:             nil ->
  # UNUSED:               create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:             "" ->
  # UNUSED:               create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:             body when is_binary(body) ->
  # UNUSED:               # Apply redaction to body before storage
  # UNUSED:               redacted_body = ReactiveProxy.DataRedactor.redact_body(body)
  # UNUSED:
  # UNUSED:               content_type =
  # UNUSED:                 ReactiveProxy.ContentTypeDetector.detect_content_type(
  # UNUSED:                   redacted_headers,
  # UNUSED:                   redacted_body
  # UNUSED:                 )
  # UNUSED:
  # UNUSED:               ReactiveProxy.BodyStorage.store_body(
  # UNUSED:                 redacted_body,
  # UNUSED:                 content_type,
  # UNUSED:                 record_id,
  # UNUSED:                 redacted_headers
  # UNUSED:               )
  # UNUSED:
  # UNUSED:             body when is_map(body) or is_list(body) ->
  # UNUSED:               json_body = Jason.encode!(body)
  # UNUSED:               # Apply redaction to JSON body
  # UNUSED:               redacted_json = ReactiveProxy.DataRedactor.redact_body(json_body)
  # UNUSED:               ReactiveProxy.BodyStorage.store_body(redacted_json, "application/json", record_id, %{})
  # UNUSED:
  # UNUSED:             body ->
  # UNUSED:               body_string = to_string(body)
  # UNUSED:               # Apply redaction to string body
  # UNUSED:               redacted_string = ReactiveProxy.DataRedactor.redact_body(body_string)
  # UNUSED:               ReactiveProxy.BodyStorage.store_body(redacted_string, "text/plain", record_id, %{})
  # UNUSED:           end
  # UNUSED:
  # UNUSED:         attrs =
  # UNUSED:           case body_storage_result do
  # UNUSED:             {:ok, storage_result} ->
  # UNUSED:               storage_attrs = convert_storage_result_to_db_attrs(storage_result)
  # UNUSED:
  # UNUSED:               %{
  # UNUSED:                 request_id: request_id,
  # UNUSED:                 status_code: response.status,
  # UNUSED:                 headers: redacted_headers,
  # UNUSED:                 response_time_ms: response_time_ms,
  # UNUSED:                 retry_count: retry_count,
  # UNUSED:                 responded_at: DateTime.utc_now(),
  # UNUSED:                 user_id: user_id
  # UNUSED:               }
  # UNUSED:               |> Map.merge(storage_attrs)
  # UNUSED:
  # UNUSED:             {:error, reason} ->
  # UNUSED:               # Fallback to empty body if storage fails
  # UNUSED:               Logger.error("Body storage failed for response: #{inspect(reason)}")
  # UNUSED:
  # UNUSED:               %{
  # UNUSED:                 request_id: request_id,
  # UNUSED:                 status_code: response.status,
  # UNUSED:                 headers: redacted_headers,
  # UNUSED:                 text_body: "[Body storage error: #{inspect(reason)}]",
  # UNUSED:                 binary_body: nil,
  # UNUSED:                 body_file_path: nil,
  # UNUSED:                 content_type: "text/plain",
  # UNUSED:                 body_size: 0,
  # UNUSED:                 storage_type: :inline_text,
  # UNUSED:                 is_truncated: false,
  # UNUSED:                 response_time_ms: response_time_ms,
  # UNUSED:                 retry_count: retry_count,
  # UNUSED:                 responded_at: DateTime.utc_now(),
  # UNUSED:                 user_id: user_id
  # UNUSED:               }
  # UNUSED:           end
  # UNUSED:
  # UNUSED:         case ReactiveProxy.Proxy.ProxyResponse.create(attrs) do
  # UNUSED:           {:ok, response} ->
  # UNUSED:             Logger.debug("Response recorded successfully: #{response.id}")
  # UNUSED:
  # UNUSED:             # Broadcast the response with request data to avoid database queries
  # UNUSED:             Phoenix.PubSub.broadcast(
  # UNUSED:               ReactiveProxy.PubSub,
  # UNUSED:               "proxy:responses",
  # UNUSED:               {:new_response, request_id, request_data, response, user_id}
  # UNUSED:             )
  # UNUSED:
  # UNUSED:           {:error, reason} ->
  # UNUSED:             Logger.error("Failed to record response: #{inspect(reason)}")
  # UNUSED:         end
  # UNUSED:       rescue
  # UNUSED:         error ->
  # UNUSED:           Logger.error("Error in record_response_async: #{inspect(error)}")
  # UNUSED:       end
  # UNUSED:     end)
  # UNUSED:   end

  # Removed record_connect_response_async and record_connection_failure_async
  # We don't record CONNECT requests/responses anymore since they're just tunnel setup

  defp get_client_ip(socket) do
    case get_socket_peername(socket) do
      {:ok, {ip, _port}} ->
        ip |> :inet.ntoa() |> to_string()

      {:error, _reason} ->
        "unknown"
    end
  end

  # Parse PROXY protocol v1 header
  # Format: PROXY TCP4 <src_ip> <dst_ip> <src_port> <dst_port>\r\n
  defp read_proxy_protocol_header(socket) do
    # Read just enough to check for "PROXY " (6 bytes)
    case :gen_tcp.recv(socket, 6, 100) do
      {:ok, <<"PROXY ">>} ->
        # It's a PROXY header, read the rest of the line
        case read_proxy_line(socket) do
          {:ok, line} ->
            parse_proxy_v1_header(line)

          {:error, _} ->
            {:error, :invalid_proxy_header}
        end

      {:ok, _other} ->
        # Not a PROXY header - this is a problem because we consumed data
        # In production with proxy_proto handler, ALL connections should have it
        Logger.warning("Expected PROXY protocol header but got regular data")
        {:error, :no_proxy_header}

      {:error, :timeout} ->
        # No data available quickly, assume no PROXY header
        {:error, :no_proxy_header}

      {:error, _reason} ->
        {:error, :no_proxy_header}
    end
  end

  defp read_proxy_line(socket) do
    # Read until we find \r\n
    read_proxy_line_acc(socket, <<>>)
  end

  defp read_proxy_line_acc(socket, acc) do
    case :gen_tcp.recv(socket, 1, 1000) do
      {:ok, <<"\r">>} ->
        case :gen_tcp.recv(socket, 1, 1000) do
          {:ok, <<"\n">>} ->
            {:ok, acc}

          _ ->
            {:error, :invalid_line_ending}
        end

      {:ok, byte} ->
        read_proxy_line_acc(socket, <<acc::binary, byte::binary>>)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_proxy_v1_header(data) do
    # Parse: TCP4 <src_ip> <dst_ip> <src_port> <dst_port>\r\n
    case String.split(data, [" ", "\r\n"], parts: 6) do
      ["TCP4", src_ip, _dst_ip, _src_port, _dst_port | _] ->
        Logger.debug("PROXY protocol v1: Client IP #{src_ip}")
        {:ok, src_ip}

      ["TCP6", src_ip, _dst_ip, _src_port, _dst_port | _] ->
        Logger.debug("PROXY protocol v1 (IPv6): Client IP #{src_ip}")
        {:ok, src_ip}

      _ ->
        Logger.warning("Invalid PROXY protocol header format")
        {:error, :invalid_proxy_header}
    end
  end

  # SSL-specific helper functions

  # Parse SSL request from socket
  # IMPORTANT: Socket must be in :http_bin packet mode before calling this function
  # to ensure paths and headers are returned as binaries (not charlists)
  defp parse_ssl_request(ssl_socket, client_ip, tenant_id, request_host) do
    initial_timeout = get_timeout(:initial_request, 30_000)

    case :ssl.recv(ssl_socket, 0, initial_timeout) do
      {:ok, {:http_request, method, uri, version}} ->
        # Set socket to read headers
        :ssl.setopts(ssl_socket, [{:packet, :httph_bin}])

        case read_ssl_headers(ssl_socket) do
          {:ok, headers} ->
            case read_ssl_body(ssl_socket, headers, tenant_id, request_host) do
              {:ok, body} ->
                request_data = %{
                  method: to_string(method),
                  uri: uri,
                  version: version,
                  headers: headers,
                  body: body,
                  # Use real client IP
                  client_ip: client_ip
                }

                {:ok, request_data}

              error ->
                error
            end

          error ->
            error
        end

      {:ok, {:http_header, _, _, _, _}} ->
        # We got a header instead of request line - the request line was already consumed
        # This happens when the socket state is out of sync
        # Reset socket to raw mode and try to read the next request
        Logger.warning("Received header instead of request line, resetting socket state")
        :ssl.setopts(ssl_socket, [{:packet, :raw}])

        # Try to read raw data for the next request
        case :ssl.recv(ssl_socket, 0, 1_000) do
          {:ok, raw_data} when is_binary(raw_data) ->
            parse_complete_raw_http_request(raw_data, client_ip)

          {:error, :closed} ->
            {:error, :closed}

          _ ->
            # If we can't get more data, return an error
            {:error, :invalid_request_state}
        end

      {:ok, {:http_error, raw_request}} ->
        # HTTP parser failed, try to extract basic info from raw request
        # Note: raw_request might be a charlist, convert to binary
        raw_binary =
          if is_list(raw_request), do: :erlang.list_to_binary(raw_request), else: raw_request

        # Check if this looks like HTTP/2 preface sent without proper ALPN negotiation
        # HTTP/2 preface contains "SM\r\n" which would cause http_error
        if String.starts_with?(raw_binary, "SM") or String.contains?(raw_binary, "PRI * HTTP/2") do
          Logger.error(
            "Received HTTP/2 preface data in HTTP/1.1 context - client protocol violation. " <>
              "ALPN did not negotiate h2 but client sent HTTP/2 data: #{inspect(raw_binary)}"
          )

          {:error, {:invalid_request, "HTTP/2 preface without ALPN negotiation"}}
        else
          Logger.warning("HTTP parser failed, attempting raw parse: #{inspect(raw_binary)}")
          # For http_error, we should try the complete parser if it looks like a full request
          if String.contains?(raw_binary, "\r\n") do
            parse_complete_raw_http_request(raw_binary, client_ip)
          else
            parse_raw_http_request(raw_binary, client_ip)
          end
        end

      {:ok, raw_data} when is_binary(raw_data) ->
        # Got raw binary data instead of parsed HTTP - parse it manually
        Logger.warning("Received raw HTTP data, parsing manually")
        parse_complete_raw_http_request(raw_data, client_ip)

      {:error, :closed} ->
        {:error, :closed}

      {:error, :timeout} = error ->
        # Idle connection timeout - normal browser connection pooling
        Logger.debug("SSL connection idle timeout (browser connection pool)")
        error

      error ->
        Logger.error("Failed to parse SSL request: #{inspect(error)}")
        error
    end
  end

  defp parse_raw_http_request(raw_request, client_ip) when is_binary(raw_request) do
    # Extract just the first line for parsing
    first_line =
      case String.split(raw_request, "\r\n", parts: 2) do
        [line | _] -> line
        _ -> raw_request
      end

    # Log suspicious data
    if String.contains?(first_line, "{") or String.contains?(first_line, "[") do
      Logger.error("JSON detected in request line: #{inspect(first_line)}")
      Logger.error("Full raw_request: #{inspect(raw_request)}")
      # If we detect JSON, this is likely not a request line at all
      # Try to find the actual request line earlier in the data
      {:error, {:invalid_request, raw_request}}
    else
      # Try to parse the raw HTTP request line
      case String.split(first_line, " ", parts: 3) do
        [method, path, version] ->
          # Check if version looks like HTTP
          if String.starts_with?(version, "HTTP") do
            # Valid HTTP request line - accept any method string
            request_data = %{
              method: method,
              uri: {:abs_path, path},
              version: {1, 1},
              headers: %{},
              body: "",
              client_ip: client_ip
            }

            {:ok, request_data}
          else
            Logger.warning(
              "Invalid HTTP version: #{inspect(version)} in request: #{inspect(first_line)}"
            )

            {:error, {:invalid_request, raw_request}}
          end

        _ ->
          Logger.warning("Invalid request line format: #{inspect(first_line)}")
          {:error, {:invalid_request, raw_request}}
      end
    end
  end

  defp parse_raw_http_request(raw_request, _client_ip) do
    {:error, {:invalid_request, raw_request}}
  end

  defp parse_complete_raw_http_request(raw_data, client_ip) when is_binary(raw_data) do
    # Split the raw data into lines
    lines = String.split(raw_data, "\r\n")

    case lines do
      [request_line | rest] ->
        # Parse the request line
        case String.split(request_line, " ", parts: 3) do
          [method, path, version] ->
            # Check if version looks like HTTP
            if String.starts_with?(version, "HTTP") do
              # Parse headers and body - accept any method as long as version is HTTP
              {headers, body} = parse_headers_and_body(rest)

              # Log if method looks suspicious
              if String.length(method) > 10 or String.contains?(method, "{") do
                Logger.error(
                  "Suspicious method detected: #{inspect(method)} for path: #{inspect(path)}"
                )
              end

              # Create request data structure
              request_data = %{
                method: method,
                uri: {:abs_path, path},
                version: parse_http_version(version),
                headers: headers,
                body: body,
                client_ip: client_ip
              }

              {:ok, request_data}
            else
              Logger.error("Invalid HTTP version in request line: #{request_line}")
              {:error, {:invalid_request, raw_data}}
            end

          _ ->
            Logger.error("Invalid request line: #{request_line}")
            {:error, {:invalid_request, raw_data}}
        end

      _ ->
        Logger.error("Empty or invalid HTTP request")
        {:error, {:invalid_request, raw_data}}
    end
  end

  defp parse_complete_raw_http_request(_raw_data, _client_ip) do
    {:error, :invalid_request}
  end

  defp parse_headers_and_body(lines) do
    parse_headers_and_body(lines, %{}, false)
  end

  defp parse_headers_and_body([], headers, _), do: {headers, ""}

  defp parse_headers_and_body(["" | rest], headers, false) do
    # Empty line marks end of headers
    body = Enum.join(rest, "\r\n")
    {headers, body}
  end

  defp parse_headers_and_body([line | rest], headers, false) do
    # Parse header line
    case String.split(line, ":", parts: 2) do
      [key, value] ->
        headers = Map.put(headers, String.trim(key), String.trim(value))
        parse_headers_and_body(rest, headers, false)

      _ ->
        # Invalid header, skip it
        parse_headers_and_body(rest, headers, false)
    end
  end

  defp parse_http_version("HTTP/1.1"), do: {1, 1}
  defp parse_http_version("HTTP/1.0"), do: {1, 0}
  defp parse_http_version("HTTP/2"), do: {2, 0}
  defp parse_http_version(_), do: {1, 1}

  defp read_ssl_headers(ssl_socket) do
    read_ssl_headers_acc(ssl_socket, %{})
  end

  defp read_ssl_headers_acc(ssl_socket, headers) do
    headers_timeout = get_timeout(:request_headers, 10_000)

    case :ssl.recv(ssl_socket, 0, headers_timeout) do
      {:ok, {:http_header, _, field, _, value}} ->
        field_str =
          case field do
            atom when is_atom(atom) -> Atom.to_string(atom)
            binary when is_binary(binary) -> binary
            other -> to_string(other)
          end

        value_str = to_string(value)
        read_ssl_headers_acc(ssl_socket, Map.put(headers, field_str, value_str))

      {:ok, :http_eoh} ->
        {:ok, headers}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_ssl_body(ssl_socket, headers, tenant_id, request_host) do
    # Check if client expects 100-continue
    expects_continue =
      Enum.any?(headers, fn {key, value} ->
        String.downcase(key) == "expect" && String.downcase(value) == "100-continue"
      end)

    # Send 100 Continue if client expects it
    if expects_continue do
      Logger.info("Client sent Expect: 100-continue, sending 100 Continue response")
      :ssl.send(ssl_socket, "HTTP/1.1 100 Continue\r\n\r\n")
    end

    # Check for chunked transfer encoding
    transfer_encoding =
      Enum.find_value(headers, fn {key, value} ->
        if String.downcase(key) == "transfer-encoding" do
          String.downcase(value)
        end
      end)

    content_length = get_content_length(headers)

    # If Transfer-Encoding: chunked is present, use streaming with body capture
    if transfer_encoding == "chunked" do
      Logger.info("Client using chunked transfer encoding (SSL), enabling streaming with capture")

      start_streaming_with_collector(ssl_socket, :chunked, headers, tenant_id, request_host)
    else
      # Regular content-length based reading
      if is_integer(content_length) and content_length > 0 do
        if content_length >= @streaming_threshold do
          # Stream large bodies (>= 64KB) with body capture
          Logger.info(
            "Large SSL request body detected (#{content_length} bytes), using streaming with capture"
          )

          start_streaming_with_collector(
            ssl_socket,
            content_length,
            headers,
            tenant_id,
            request_host
          )
        else
          # Buffer small bodies (< 64KB) in memory
          :ssl.setopts(ssl_socket, [{:packet, :raw}])
          body_timeout = get_timeout(:request_body, 60_000)
          :ssl.recv(ssl_socket, content_length, body_timeout)
        end
      else
        {:ok, ""}
      end
    end
  end

  defp make_upstream_https_request(request_data, host, port, tenant_id, opts) do
    # Build the full URL for the upstream request - handle URI tuple properly
    path =
      case request_data.uri do
        {:abs_path, path} ->
          path

        {:absoluteURI, _scheme, _host, _port, path} ->
          path

        uri when is_binary(uri) ->
          # If it's a binary string, check if it starts with /
          if String.starts_with?(uri, "/"), do: uri, else: "/" <> uri

        other ->
          Logger.warning("Unexpected URI format: #{inspect(other)}")
          "/" <> to_string(other)
      end

    url = "https://#{host}:#{port}#{path}"

    Logger.debug(
      "Making upstream HTTPS request to: #{url} (URI was: #{inspect(request_data.uri)})"
    )

    # Use our existing make_upstream_request function, passing through client_socket if provided
    make_upstream_request(request_data, url, tenant_id, opts)
  end

  defp build_url_from_request(request_data, host, port) do
    # Handle URI tuple properly for URL building
    path =
      case request_data.uri do
        {:abs_path, path} -> path
        {:absoluteURI, _scheme, _host, _port, path} -> path
        uri when is_binary(uri) -> uri
        other -> to_string(other)
      end

    "https://#{host}:#{port}#{path}"
  end

  # Adds spy test result headers to the response
  defp add_assertion_result_headers(%Req.Response{} = response, assertion_result) do
    base_headers = %{
      "reactive-proxy-test-executed" => ["true"],
      "reactive-proxy-test-type" => ["spy"],
      "reactive-proxy-test-id" => [to_string(assertion_result.test_id)],
      "reactive-proxy-test-result" => [to_string(assertion_result.status)]
    }

    # Add failure reasons if there are any
    headers_with_failures =
      if assertion_result.status == :failure && assertion_result.assertion_results do
        # Extract failure reasons from all failed assertions
        # NOTE: assertion_results uses ATOM keys, not string keys
        failure_reasons =
          assertion_result.assertion_results
          |> Map.get(:assertions, [])
          |> Enum.filter(fn assertion -> !Map.get(assertion, :passed) end)
          |> Enum.map(fn assertion -> Map.get(assertion, :reason) end)
          |> Enum.reject(&is_nil/1)
          |> Enum.join("; ")

        if failure_reasons != "" do
          Map.put(base_headers, "reactive-proxy-test-failure-reason", [failure_reasons])
        else
          base_headers
        end
      else
        base_headers
      end

    new_headers = Map.merge(response.headers, headers_with_failures)
    %{response | headers: new_headers}
  end

  defp send_ssl_response_to_client(ssl_socket, %Req.Response{} = response) do
    # Handle nil status (connection closed without response)
    if response.status == nil do
      Logger.error("Received response with nil status from upstream, returning 502 Bad Gateway")

      error_response =
        "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: 84\r\nConnection: close\r\n\r\nBad Gateway\n\nThe upstream server closed the connection without sending a response.\n"

      :ssl.send(ssl_socket, error_response)
      :ssl.close(ssl_socket)
      {:error, :no_status_from_upstream}
    else
      # Send status line
      status_line = "HTTP/1.1 #{response.status} #{get_status_text(response.status)}\r\n"
      :ssl.send(ssl_socket, status_line)

      # Prepare body
      body_binary =
        if response.body do
          case response.body do
            binary when is_binary(binary) -> binary
            other -> Jason.encode!(other)
          end
        else
          ""
        end

      # Filter headers and add Content-Length
      filtered_headers =
        response.headers
        |> Enum.reject(fn {key, _values} ->
          # Remove hop-by-hop headers and headers we'll set ourselves
          # Keep content-encoding since we're passing compressed body through
          String.downcase(key) in [
            # We're not using chunked encoding
            "transfer-encoding",
            # We'll add our own calculated length
            "content-length",
            # Connection-specific, shouldn't be forwarded
            "connection",
            # Connection-specific settings
            "keep-alive",
            # Proxy-specific authentication
            "proxy-authenticate",
            # Contains proxy credentials
            "proxy-authorization",
            # Related to chunked encoding
            "trailer",
            # Connection upgrade negotiation
            "upgrade",
            # Old HTTP/1.0 proxy header
            "proxy-connection"
          ]
        end)

      # Send filtered headers
      Enum.each(filtered_headers, fn {key, values} when is_list(values) ->
        Enum.each(values, fn value ->
          header_line = "#{key}: #{value}\r\n"
          :ssl.send(ssl_socket, header_line)
        end)
      end)

      # Add Content-Length header
      content_length = byte_size(body_binary)
      content_length_line = "Content-Length: #{content_length}\r\n"
      :ssl.send(ssl_socket, content_length_line)

      # Add Connection: keep-alive to enable HTTP keep-alive on client connection
      # This tells the client they can reuse the connection for subsequent requests
      :ssl.send(ssl_socket, "Connection: keep-alive\r\n")

      # End headers
      :ssl.send(ssl_socket, "\r\n")

      # Send body
      if byte_size(body_binary) > 0 do
        :ssl.send(ssl_socket, body_binary)
      end

      # Reset socket to HTTP packet mode for next request
      :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])
    end
  end

  # Legacy function for backward compatibility
  defp send_ssl_error_response(ssl_socket, status_code, status_text) do
    send_ssl_error_response(ssl_socket, status_code, status_text, %{})
  end

  # New function with headers support
  defp send_ssl_error_response(ssl_socket, status_code, status_text, headers) do
    send_ssl_error_response(ssl_socket, status_code, status_text, headers, nil)
  end

  # Full function with error details
  defp send_ssl_error_response(ssl_socket, status_code, status_text, headers, error_reason) do
    # Send detailed error body for client and server errors that we handle
    detailed_error_codes = [400, 413, 414, 431, 408, 502, 504, 507]

    if error_reason && status_code in detailed_error_codes do
      # Format error body based on Accept header
      {content_type, format} = determine_error_content_type(headers)
      body = format_error_body(status_code, status_text, error_reason, format)
      body_size = byte_size(body)

      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Type: #{content_type}; charset=utf-8\r\n" <>
          "Content-Length: #{body_size}\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n" <>
          body

      :ssl.send(ssl_socket, response)
    else
      # No error details or unsupported code, send empty response
      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Length: 0\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n"

      :ssl.send(ssl_socket, response)
    end
  end

  defp get_status_text(200), do: "OK"
  defp get_status_text(201), do: "Created"
  defp get_status_text(202), do: "Accepted"
  defp get_status_text(204), do: "No Content"
  defp get_status_text(301), do: "Moved Permanently"
  defp get_status_text(302), do: "Found"
  defp get_status_text(303), do: "See Other"
  defp get_status_text(304), do: "Not Modified"
  defp get_status_text(307), do: "Temporary Redirect"
  defp get_status_text(308), do: "Permanent Redirect"
  defp get_status_text(400), do: "Bad Request"
  defp get_status_text(401), do: "Unauthorized"
  defp get_status_text(403), do: "Forbidden"
  defp get_status_text(404), do: "Not Found"
  defp get_status_text(408), do: "Request Timeout"
  defp get_status_text(413), do: "Payload Too Large"
  defp get_status_text(414), do: "URI Too Long"
  defp get_status_text(429), do: "Too Many Requests"
  defp get_status_text(431), do: "Request Header Fields Too Large"
  defp get_status_text(500), do: "Internal Server Error"
  defp get_status_text(502), do: "Bad Gateway"
  defp get_status_text(503), do: "Service Unavailable"
  defp get_status_text(504), do: "Gateway Timeout"
  defp get_status_text(507), do: "Insufficient Storage"
  defp get_status_text(_), do: "Unknown"

  # Helper functions for body storage conversion

  # Helper functions for ignored hosts

  def should_ignore_host?(host, tenant_id) when is_binary(host) do
    # Strip any port that might be in the host string
    clean_host =
      case String.split(host, ":", parts: 2) do
        [hostname, _port] -> hostname
        [hostname] -> hostname
      end

    # Get recording mode and host lists from cache for the specific tenant (no database query!)
    recording_mode = Settings.get_recording_mode(tenant_id)

    result =
      case recording_mode do
        :record_selected ->
          # In record_selected mode: ignore (passthrough) everything EXCEPT recorded_hosts
          recorded_hosts = Settings.get_recorded_hosts(tenant_id)

          Logger.debug(
            "Checking if #{clean_host} should be recorded for tenant #{inspect(tenant_id)} (record_selected mode). Recorded hosts: #{inspect(recorded_hosts)}"
          )

          # Return true (ignore/passthrough) if host is NOT in recorded_hosts
          not Enum.any?(recorded_hosts, fn pattern ->
            match_host_pattern?(clean_host, pattern)
          end)

        _ ->
          # Default :record_all mode: record everything EXCEPT ignored_hosts (current behavior)
          ignored_hosts = Settings.get_ignored_hosts(tenant_id)

          Logger.debug(
            "Checking if #{clean_host} should be ignored for tenant #{inspect(tenant_id)} (record_all mode). Ignored hosts: #{inspect(ignored_hosts)}"
          )

          # Return true (ignore/passthrough) if host is in ignored_hosts
          Enum.any?(ignored_hosts, fn pattern ->
            match_host_pattern?(clean_host, pattern)
          end)
      end

    Logger.debug("Host #{clean_host} should be ignored (passthrough): #{result}")
    result
  end

  def should_ignore_host?(_, _), do: false

  # Determine if SSL termination should be used based on port number
  # Removed should_use_ssl_termination? - now using protocol detection instead

  defp match_host_pattern?(host, pattern) do
    cond do
      # Exact match
      host == pattern ->
        true

      # Wildcard subdomain match (e.g., *.example.com)
      String.starts_with?(pattern, "*.") ->
        domain = String.slice(pattern, 2..-1//1)
        String.ends_with?(host, domain)

      # Check if pattern is a base domain that should match subdomains
      # e.g., "google.com" should match "www.google.com", "mail.google.com", etc.
      !String.contains?(pattern, "*") ->
        host == pattern || String.ends_with?(host, "." <> pattern)

      # No match
      true ->
        false
    end
  end

  defp extract_host_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when not is_nil(host) -> host
      _ -> nil
    end
  end

  defp extract_host_from_url(_), do: nil

  # Helper functions for redirect tracking
  defp get_header_value(headers, header_name) do
    header_name_lower = String.downcase(header_name)

    case Enum.find(headers, fn {key, _value} ->
           String.downcase(key) == header_name_lower
         end) do
      {_key, values} when is_list(values) -> List.first(values)
      {_key, value} -> value
      nil -> nil
    end
  end

  # Determine appropriate HTTP status code based on error type
  defp determine_error_status(reason) do
    case reason do
      # Client errors (4xx)
      %Req.HTTPError{reason: {:invalid_request_target, _}} ->
        {400, "Bad Request"}

      %Req.HTTPError{reason: {:request_uri_too_long, _}} ->
        {414, "URI Too Long"}

      %Req.HTTPError{reason: {:header_too_large, _}} ->
        {431, "Request Header Fields Too Large"}

      %Req.HTTPError{reason: {:invalid_header, _}} ->
        {400, "Bad Request"}

      # Our own body size error
      {:error, :body_too_large} ->
        {413, "Payload Too Large"}

      # Timeout errors - need to distinguish
      %Req.TransportError{reason: :timeout} ->
        {504,
         "Gateway Timeout - Upstream server did not respond within #{get_timeout(:upstream_response, 600_000)}ms"}

      # Also handle timeout as an atom (from Mint client)
      :timeout ->
        {504, "Gateway Timeout"}

      # Handle pool timeout from Mint
      :pool_timeout ->
        {504, "Gateway Timeout"}

      # Connection errors - all 502s
      %Req.TransportError{reason: :econnrefused} ->
        {502, "Bad Gateway"}

      %Req.TransportError{reason: :nxdomain} ->
        {502, "Bad Gateway"}

      %Req.TransportError{reason: :ehostunreach} ->
        {502, "Bad Gateway"}

      %Req.TransportError{reason: :closed} ->
        {502, "Bad Gateway"}

      %Req.TransportError{reason: :enotconn} ->
        {502, "Bad Gateway"}

      # Handle connection errors from Mint client as atoms
      :connection_refused ->
        {502, "Bad Gateway"}

      :dns_resolution_failed ->
        {502, "Bad Gateway"}

      :no_route_to_host ->
        {502, "Bad Gateway"}

      :ssl_handshake_failed ->
        {502, "Bad Gateway"}

      # Storage errors
      {:error, :storage_failed} ->
        {507, "Insufficient Storage"}

      # Default to 502 for unknown errors
      _ ->
        {502, "Bad Gateway"}
    end
  end

  # Error formatting helpers - specific structs first, then atoms
  defp format_error_reason(%Req.HTTPError{reason: {:invalid_request_target, uri}}) do
    """
    Malformed URI - The request URI contains invalid or unencoded characters.

    URI: #{uri}

    Common issues:
    - Special characters like ^, [, ], {, }, |, \, `, and spaces must be URL-encoded
    - Use %5E for ^, %20 for space, etc.
    - Ensure query parameters are properly encoded
    """
  end

  defp format_error_reason(%Req.HTTPError{reason: {:request_uri_too_long, details}}) do
    """
    URI Too Long - The request URI exceeds the maximum allowed length.

    Maximum URI length: 8192 characters

    Consider:
    - Moving parameters to the request body (use POST instead of GET)
    - Shortening or removing unnecessary query parameters
    - Breaking the request into multiple smaller requests

    Details: #{inspect(details)}
    """
  end

  defp format_error_reason(%Req.HTTPError{reason: {:header_too_large, details}}) do
    """
    Request Header Fields Too Large - The request headers exceed the maximum allowed size.

    Maximum header size: 8KB per header, 32KB total

    Common causes:
    - Too many cookies being sent
    - Extremely long authorization tokens
    - Custom headers with excessive data

    Consider:
    - Reducing the number of headers
    - Shortening header values
    - Moving data to the request body

    Details: #{inspect(details)}
    """
  end

  defp format_error_reason(%Req.HTTPError{reason: {:invalid_header, details}}) do
    """
    Invalid Header Format - The request contains malformed header fields.

    Common issues:
    - Header names containing invalid characters
    - Missing colon separator
    - Control characters in header values

    Details: #{inspect(details)}
    """
  end

  defp format_error_reason(%Req.HTTPError{reason: reason}),
    do: "HTTP protocol error - #{inspect(reason)}"

  defp format_error_reason(%Req.TransportError{reason: :nxdomain}),
    do: "DNS resolution failed - Could not resolve the upstream server hostname"

  defp format_error_reason(%Req.TransportError{reason: :econnrefused}),
    do: "Connection refused - The upstream server is not accepting connections"

  defp format_error_reason(%Req.TransportError{reason: :timeout}) do
    timeout_ms = get_timeout(:upstream_response, 600_000)
    timeout_seconds = div(timeout_ms, 1000)

    """
    Gateway Timeout - The upstream server did not respond within the timeout period.

    Timeout: #{timeout_seconds} seconds (#{div(timeout_seconds, 60)} minutes)

    Possible causes:
    - Upstream server is overloaded or unresponsive
    - Network issues between proxy and upstream server
    - Long-running operation on upstream server
    - Deadlock or infinite loop in upstream application

    Consider:
    - Retrying the request
    - Checking upstream server health
    - Breaking down long operations into smaller chunks
    """
  end

  defp format_error_reason(%Req.TransportError{reason: :ehostunreach}),
    do: "Host unreachable - Cannot reach the upstream server"

  defp format_error_reason(%Req.TransportError{reason: :enotconn}),
    do: "Not connected - The connection to the upstream server was lost"

  defp format_error_reason(%Req.TransportError{reason: :closed}),
    do: "Connection closed - The upstream server closed the connection unexpectedly"

  defp format_error_reason(%Req.TransportError{reason: reason}), do: format_error_reason(reason)

  defp format_error_reason(%RuntimeError{message: message}) when is_binary(message) do
    cond do
      String.contains?(message, "Finch was unable to provide a connection") ->
        "Connection pool exhausted - Too many concurrent requests"

      String.contains?(message, "timeout") ->
        "Request timeout - The upstream server took too long to respond"

      true ->
        "Server error - #{String.slice(message, 0, 100)}"
    end
  end

  defp format_error_reason({:error, :body_too_large}) do
    """
    Payload Too Large - The request body exceeds the maximum allowed size.

    Maximum body size: 100MB

    Consider:
    - Compressing the request data
    - Splitting into multiple smaller requests
    - Using chunked transfer encoding
    - Uploading large files separately
    """
  end

  defp format_error_reason({:error, :storage_failed}) do
    """
    Insufficient Storage - The proxy server cannot store the request/response data.

    This may be due to:
    - Disk space limitations
    - File system permissions
    - Storage quota exceeded

    Please contact the proxy administrator if this persists.
    """
  end

  defp format_error_reason(:econnrefused),
    do: "Connection refused - The upstream server is not accepting connections"

  defp format_error_reason(:timeout),
    do: "Request timeout - The upstream server took too long to respond"

  defp format_error_reason(:nxdomain),
    do: "DNS resolution failed - Could not resolve the upstream server hostname"

  defp format_error_reason(:ehostunreach),
    do: "Host unreachable - Cannot reach the upstream server"

  defp format_error_reason(:closed),
    do: "Connection closed - The upstream server closed the connection unexpectedly"

  defp format_error_reason(:enotconn),
    do: "Not connected - The connection to the upstream server was lost"

  defp format_error_reason({:timeout, _}),
    do: "Request timeout - The upstream server took too long to respond"

  # Handle connection_failed with detailed error from Mint
  defp format_error_reason({:connection_failed, %Mint.TransportError{reason: reason}}) do
    format_connection_failed_reason(reason)
  end

  defp format_error_reason({:connection_failed, reason}) do
    """
    Connection Failed - Could not establish connection to the upstream server.

    #{format_connection_failed_reason(reason)}
    """
  end

  defp format_error_reason(:connection_failed) do
    """
    Connection Failed - Could not establish connection to the upstream server.

    This may be due to:
    - SSL/TLS certificate verification failure
    - Network connectivity issues
    - Firewall blocking the connection
    - Invalid proxy configuration

    Check the proxy logs for more details.
    """
  end

  defp format_error_reason(reason) when is_atom(reason), do: "Network error - #{reason}"
  defp format_error_reason(reason) when is_binary(reason), do: "Error - #{reason}"

  defp format_error_reason(_reason),
    do: "An unexpected error occurred while connecting to the upstream server"

  # Record upstream certificate verification errors
  defp maybe_record_upstream_certificate_error(error_reason, request_data, prepared_request) do
    # Extract SSL/TLS certificate errors from various error formats
    Logger.info(
      "[SSL Error] maybe_record_upstream_certificate_error CALLED with error: #{inspect(error_reason)}"
    )

    Logger.debug("[SSL Error Debug] Checking error_reason: #{inspect(error_reason)}")

    case extract_certificate_error(error_reason) do
      {:ok, {error_type, error_message}} ->
        Logger.debug(
          "[SSL Error Debug] extract_certificate_error returned: {:ok, {#{inspect(error_type)}, #{inspect(error_message)}}}"
        )

        Logger.debug("[SSL Error Debug] prepared_request: #{inspect(prepared_request)}")
        Logger.debug("[SSL Error Debug] request_data: #{inspect(request_data)}")

        # Extract host and port from request
        {host, port} =
          cond do
            # prepared_request has a :url field
            prepared_request && Map.has_key?(prepared_request, :url) ->
              Logger.debug("[SSL Error Debug] Using prepared_request.url")
              uri = URI.parse(prepared_request.url)
              {uri.host || "unknown", uri.port || 443}

            # request_data.headers["Host"] might have the host
            request_data && Map.has_key?(request_data, :headers) ->
              Logger.debug("[SSL Error Debug] Using request_data.headers[Host]")

              host_header =
                Map.get(request_data.headers, "Host") || Map.get(request_data.headers, "host")

              if host_header do
                case String.split(host_header, ":") do
                  [h, p] -> {h, String.to_integer(p)}
                  [h] -> {h, 443}
                end
              else
                {"unknown", 443}
              end

            true ->
              {"unknown", 443}
          end

        # Get tenant_id
        tenant_id =
          cond do
            prepared_request && Map.has_key?(prepared_request, :tenant_id) ->
              prepared_request.tenant_id

            request_data && Map.has_key?(request_data, :auth_info) ->
              get_in(request_data, [:auth_info, :tenant_id])

            true ->
              nil
          end

        Logger.debug(
          "[SSL Error Debug] Extracted host: #{host}, port: #{port}, tenant_id: #{inspect(tenant_id)}"
        )

        if tenant_id && host != "unknown" do
          Logger.debug("[SSL Error Debug] Attempting to create certificate error record")

          attrs = %{
            tenant_id: tenant_id,
            host: host,
            port: port,
            error_direction: :upstream,
            error_type: error_type,
            error_message: error_message,
            occurred_at: DateTime.utc_now()
          }

          Logger.debug("[SSL Error Debug] Certificate error attrs: #{inspect(attrs)}")

          case CertificateError.create(attrs, authorize?: false, tenant: tenant_id) do
            {:ok, error_record} ->
              Logger.info(
                "[SSL Error] Recorded upstream certificate error for #{host}:#{port} - #{error_type}"
              )

              # Broadcast to LiveView subscribers via StreamBuffer
              # Ensure tenant_id is a string
              tenant_id_str =
                case tenant_id do
                  <<_::128>> -> Ecto.UUID.cast!(tenant_id)
                  str when is_binary(str) -> str
                end

              # Build tenant-specific stream type
              stream_type = String.to_atom("certificate_errors_tenant_#{tenant_id_str}")

              ReactiveProxy.StreamBuffer.add_message(
                stream_type,
                {:certificate_error_created, error_record},
                %{tenant_id: tenant_id_str}
              )

              :ok

            {:error, error} ->
              Logger.error("[SSL Error] Failed to record upstream error: #{inspect(error)}")
              :error
          end
        else
          Logger.warning(
            "[SSL Error] Skipping certificate error recording - tenant_id: #{inspect(tenant_id)}, host: #{host}"
          )

          :skip
        end

      :not_certificate_error ->
        Logger.debug("[SSL Error Debug] Not a certificate error, skipping")
        :skip
    end
  end

  # Extract certificate error details from various error formats
  defp extract_certificate_error(error_reason) do
    case error_reason do
      # Double-wrapped Req.TransportError (from HttpClientAdapter)
      %Req.TransportError{
        reason: %Req.TransportError{
          reason: {:connection_failed, %Mint.TransportError{reason: reason}}
        }
      } ->
        Logger.debug("[SSL Error Debug] Matched double-wrapped Req.TransportError pattern")
        extract_mint_certificate_error(reason)

      # Req.TransportError with connection_failed and Mint.TransportError
      %Req.TransportError{reason: {:connection_failed, %Mint.TransportError{reason: reason}}} ->
        Logger.debug(
          "[SSL Error Debug] Matched Req.TransportError with connection_failed pattern"
        )

        extract_mint_certificate_error(reason)

      # Direct Mint.TransportError
      %Mint.TransportError{reason: reason} ->
        Logger.debug("[SSL Error Debug] Matched direct Mint.TransportError pattern")
        extract_mint_certificate_error(reason)

      # Nested error tuple
      {:connection_failed, %Mint.TransportError{reason: reason}} ->
        Logger.debug("[SSL Error Debug] Matched nested error tuple pattern")
        extract_mint_certificate_error(reason)

      # TLS alert directly
      {:tls_alert, alert} ->
        Logger.debug("[SSL Error Debug] Matched direct TLS alert pattern: #{inspect(alert)}")
        classify_tls_alert(alert)

      _ ->
        Logger.debug("[SSL Error Debug] No pattern matched in extract_certificate_error")
        :not_certificate_error
    end
  end

  # Extract certificate error from Mint error reason
  defp extract_mint_certificate_error(reason) do
    Logger.debug(
      "[SSL Error Debug] extract_mint_certificate_error called with: #{inspect(reason)}"
    )

    case reason do
      {:tls_alert, alert} ->
        Logger.debug("[SSL Error Debug] Found TLS alert in Mint error: #{inspect(alert)}")
        classify_tls_alert(alert)

      _ ->
        Logger.debug("[SSL Error Debug] Mint error is not a TLS alert")
        :not_certificate_error
    end
  end

  # Classify TLS alert into certificate error type
  defp classify_tls_alert(alert) do
    Logger.debug("[SSL Error Debug] classify_tls_alert called with: #{inspect(alert)}")

    case alert do
      {:handshake_failure, message} when is_list(message) or is_binary(message) ->
        message_str = to_string(message)
        Logger.debug("[SSL Error Debug] Handshake failure message: #{message_str}")

        cond do
          String.contains?(message_str, "selfsigned_peer") ->
            Logger.debug("[SSL Error Debug] Matched selfsigned_peer")
            {:ok, {:self_signed, "Self-signed certificate rejected"}}

          String.contains?(message_str, "unknown_ca") ->
            {:ok, {:unknown_ca, "Certificate signed by unknown authority"}}

          String.contains?(message_str, "certificate_expired") ->
            {:ok, {:expired, "Certificate has expired"}}

          String.contains?(message_str, "hostname_mismatch") ->
            {:ok, {:hostname_mismatch, "Certificate hostname does not match"}}

          true ->
            {:ok, {:unknown, "SSL handshake failed: #{inspect(alert)}"}}
        end

      {:unknown_ca, _} ->
        {:ok, {:unknown_ca, "Certificate signed by unknown authority"}}

      {:bad_certificate, _} ->
        {:ok, {:unknown, "Bad certificate"}}

      {:certificate_expired, _} ->
        {:ok, {:expired, "Certificate has expired"}}

      {:certificate_revoked, _} ->
        {:ok, {:revoked, "Certificate has been revoked"}}

      _ ->
        :not_certificate_error
    end
  end

  # Helper to format specific connection failure reasons
  defp format_connection_failed_reason({:tls_alert, {:bad_certificate, message}})
       when is_list(message) do
    msg_str = List.to_string(message)

    cond do
      String.contains?(msg_str, "selfsigned_peer") ->
        """
        SSL Certificate Error - Self-signed certificate rejected

        The server presented a self-signed certificate that could not be verified.

        To resolve this:
        1. Add the server's CA certificate to your tenant's trusted certificates
        2. Or configure the tenant to skip verification for this hostname
        3. Or use a certificate signed by a trusted Certificate Authority

        Server certificate details are logged in the proxy error log.
        """

      String.contains?(msg_str, "unknown_ca") ->
        """
        SSL Certificate Error - Unknown Certificate Authority

        The server's certificate was signed by an unknown or untrusted CA.

        To resolve this:
        1. Add the signing CA certificate to your tenant's trusted certificates
        2. Or configure the tenant to skip verification for this hostname
        3. Verify the server is using the correct certificate

        Server certificate details are logged in the proxy error log.
        """

      true ->
        """
        SSL Certificate Error - #{msg_str}

        The server's SSL/TLS certificate could not be verified.

        To resolve this:
        1. Check the certificate is valid and not expired
        2. Add required CA certificates to your tenant's trusted certificates
        3. Or configure the tenant to skip verification for this hostname

        Server certificate details are logged in the proxy error log.
        """
    end
  end

  defp format_connection_failed_reason({:tls_alert, alert}) do
    """
    SSL/TLS Handshake Failed - #{inspect(alert)}

    The SSL/TLS connection could not be established due to a handshake error.

    Common causes:
    - Protocol version mismatch
    - Cipher suite incompatibility
    - Certificate verification failure
    - Invalid server configuration

    Check the proxy logs for more details.
    """
  end

  defp format_connection_failed_reason(reason) do
    "Underlying error: #{inspect(reason)}"
  end

  defp determine_error_content_type(headers) when is_map(headers) do
    accept_header = Map.get(headers, "Accept") || Map.get(headers, "accept") || "text/plain"
    determine_error_content_type_from_string(accept_header)
  end

  defp determine_error_content_type(headers) when is_list(headers) do
    accept_header = get_header_value(headers, "Accept") || "text/plain"
    determine_error_content_type_from_string(accept_header)
  end

  defp determine_error_content_type(_), do: {"text/plain", :text}

  defp determine_error_content_type_from_string(accept_header) do
    cond do
      String.contains?(accept_header, "application/json") -> {"application/json", :json}
      String.contains?(accept_header, "application/xml") -> {"application/xml", :xml}
      String.contains?(accept_header, "text/xml") -> {"text/xml", :xml}
      String.contains?(accept_header, "text/plain") -> {"text/plain", :text}
      true -> {"text/plain", :text}
    end
  end

  defp format_error_body(status_code, status_text, error_reason, format) do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
    formatted_reason = format_error_reason(error_reason)

    # Build canonical JSON structure first
    base_error = %{
      error: status_text,
      message: "The proxy server encountered an error while processing your request",
      status: status_code,
      timestamp: timestamp
    }

    # Add structured details for specific error types
    error_data =
      case error_reason do
        %Req.HTTPError{reason: {:invalid_request_target, uri}} ->
          Map.merge(base_error, %{
            reason: "Malformed URI - The request URI contains invalid or unencoded characters",
            details: %{
              uri: uri,
              hint: "Special characters must be URL-encoded (e.g., ^ as %5E, space as %20)"
            }
          })

        %Req.HTTPError{reason: {:request_uri_too_long, _}} ->
          Map.merge(base_error, %{
            reason: "URI Too Long",
            details: %{
              max_length: 8192,
              hint: "Move parameters to request body or shorten the URI"
            }
          })

        %Req.HTTPError{reason: {:header_too_large, _}} ->
          Map.merge(base_error, %{
            reason: "Request Header Fields Too Large",
            details: %{
              max_header_size: "8KB per header, 32KB total",
              hint: "Reduce header size or number of headers"
            }
          })

        {:error, :body_too_large} ->
          Map.merge(base_error, %{
            reason: "Payload Too Large",
            details: %{
              max_size: "100MB",
              hint: "Compress or split the request into smaller chunks"
            }
          })

        %Req.TransportError{reason: :timeout} ->
          Map.merge(base_error, %{
            reason: "Gateway Timeout",
            details: %{
              timeout: "600 seconds",
              hint: "The upstream server took too long to respond"
            }
          })

        _ ->
          Map.put(base_error, :reason, formatted_reason)
      end

    # Transform canonical structure to requested format
    case format do
      :json ->
        Jason.encode!(error_data)

      :xml ->
        error_to_xml(error_data)

      _ ->
        error_to_text(error_data)
    end
  end

  defp error_to_xml(error_data) do
    details_xml =
      case Map.get(error_data, :details) do
        nil ->
          ""

        details ->
          details_items =
            Enum.map(details, fn {k, v} ->
              "    <#{k}>#{escape_xml(to_string(v))}</#{k}>"
            end)

          if Enum.any?(details_items) do
            "\n  <details>\n#{Enum.join(details_items, "\n")}\n  </details>"
          else
            ""
          end
      end

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <error>
      <title>#{escape_xml(error_data.error)}</title>
      <message>#{escape_xml(error_data.message)}</message>
      <status>#{error_data.status}</status>
      <reason>#{escape_xml(error_data.reason)}</reason>
      <timestamp>#{error_data.timestamp}</timestamp>#{details_xml}
    </error>
    """
  end

  defp error_to_text(error_data) do
    # Build text representation with optional details
    details_text =
      case Map.get(error_data, :details) do
        nil ->
          ""

        details when details == %{} ->
          ""

        details ->
          hint = Map.get(details, :hint)

          if hint do
            "\nHint: #{hint}"
          else
            ""
          end
      end

    """
    #{error_data.error}

    #{error_data.message}

    #{error_data.reason}#{details_text}
    Time: #{error_data.timestamp}
    """
  end

  defp escape_xml(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  defp record_passthrough_stats(tenant_id, prepared_request, response, response_time_ms, reason) do
    # Handle both full structure (from broadcast_request) and minimal structure
    # In minimal structure: %{request_data: ..., url: ..., user_id: ...}
    # In full structure: method/headers/body at top level
    {method, headers, body} =
      case prepared_request do
        %{request_data: request_data} ->
          # Minimal structure - extract from request_data
          {
            Map.get(request_data, :method, "GET"),
            Map.get(request_data, :headers, %{}),
            Map.get(request_data, :body, "")
          }

        _ ->
          # Full structure - access directly
          {
            Map.get(prepared_request, :method, "GET"),
            Map.get(prepared_request, :headers, %{}),
            Map.get(prepared_request, :body, "")
          }
      end

    # Extract host from URL
    host =
      case URI.parse(prepared_request.url) do
        %URI{host: host} when is_binary(host) -> host
        _ -> "unknown"
      end

    # Calculate bytes
    response_body = Map.get(response, :body, "")

    bytes_sent =
      byte_size(method <> " " <> prepared_request.url <> " HTTP/1.1\r\n") +
        estimate_headers_size(headers) +
        byte_size(body || "")

    bytes_received =
      byte_size("HTTP/1.1 #{response.status}\r\n") +
        estimate_headers_size(response.headers) +
        byte_size(response_body || "")

    # Record to passthrough stats
    ReactiveProxy.Proxy.PassthroughStatsCollector.record_passthrough_request(
      tenant_id,
      %{
        type: :http_passthrough,
        host: host,
        status_code: response.status,
        bytes_sent: bytes_sent,
        bytes_received: bytes_received,
        response_time_ms: response_time_ms,
        request_count: 1,
        reason: reason
      }
    )
  rescue
    error ->
      Logger.error("[HttpProxyServer] Failed to record passthrough stats: #{inspect(error)}")
  end

  defp estimate_headers_size(headers) when is_map(headers) do
    headers
    |> Enum.reduce(0, fn {key, value}, acc ->
      # Each header is "Key: Value\r\n"
      acc + byte_size(to_string(key)) + 2 + byte_size(to_string(value)) + 2
    end)
    # Add final \r\n
    |> Kernel.+(2)
  end

  defp estimate_headers_size(_), do: 2

  # Redirect loop detection using ETS for tracking
  defp check_redirect_loop(request_data, host, location) do
    # Create a unique key for this request chain
    request_key =
      {request_data.client_ip, request_data.method, extract_path_from_uri(request_data.uri)}

    # Get or create redirect chain tracking table
    table_name = :redirect_chains
    ensure_redirect_table_exists(table_name)

    # Get current chain
    chain =
      case :ets.lookup(table_name, request_key) do
        [{^request_key, existing_chain}] -> existing_chain
        [] -> []
      end

    # Add current redirect to chain
    new_entry = {host, location, System.system_time(:second)}
    updated_chain = [new_entry | chain]

    # Check for loops
    if detect_loop_in_chain(updated_chain) do
      Logger.warning(
        "⚠️  REDIRECT LOOP DETECTED for #{host}! Chain: #{inspect(Enum.reverse(updated_chain))}"
      )

      # Clean up the chain since we detected a loop
      :ets.delete(table_name, request_key)
    else
      # Store updated chain with TTL (5 minutes)
      :ets.insert(table_name, {request_key, updated_chain})

      # Schedule cleanup
      Process.send_after(self(), {:cleanup_redirect_chain, table_name, request_key}, 300_000)

      # Warn if chain is getting long
      if length(updated_chain) > 5 do
        Logger.warning("⚠️  Long redirect chain (#{length(updated_chain)} redirects) for #{host}")
      end
    end
  end

  defp ensure_redirect_table_exists(table_name) do
    case :ets.whereis(table_name) do
      :undefined ->
        :ets.new(table_name, [:named_table, :public, :set])

      _ ->
        :ok
    end
  end

  defp extract_path_from_uri({:abs_path, path}) do
    # Split off query string if present
    case String.split(path, "?", parts: 2) do
      [path_only, _query] -> path_only
      [path_only] -> path_only
    end
  end

  defp extract_path_from_uri({:absoluteURI, _, _, _, path}), do: path

  defp extract_path_from_uri(uri) when is_binary(uri) do
    # Handle string URIs (from HTTP proxy requests)
    case URI.parse(uri) do
      %URI{path: path} when is_binary(path) and path != "" -> path
      _ -> "/"
    end
  end

  defp extract_path_from_uri(_), do: "/"

  defp detect_loop_in_chain(chain) when length(chain) < 2, do: false

  defp detect_loop_in_chain(chain) do
    # Check if any location appears multiple times in the chain
    locations = Enum.map(chain, fn {_host, location, _time} -> location end)

    # If we see the same location twice, it's likely a loop
    length(locations) != length(Enum.uniq(locations))
  end

  # Routing Rules Integration

  # Helper to check if exchange recording is enabled based on compiler options
  def should_record_exchange(_request_data, tenant_id) do
    # First check what evaluation mode we're in
    case ReactiveProxy.RoutingRules.RuleEvaluator.get_evaluation_mode(tenant_id) do
      {:compiled, _module_name, version} ->
        # We're using compiled rules, check the compiler options
        case get_compiler_options_for_version(tenant_id, version) do
          {:ok, options} ->
            # Check if record_exchanges is enabled (handle both string and atom keys)
            Map.get(options, "record_exchanges", false) ||
              Map.get(options, :record_exchanges, false)

          _ ->
            # Default to recording if we can't get options
            true
        end

      :interpreted ->
        # For interpreted mode, always record
        true
    end
  end

  def should_record_based_on_rate_limit(nil), do: true

  def should_record_based_on_rate_limit(tenant_id) do
    # Check rate limit - returns true if recording is allowed, false if rate limited
    case ReactiveProxy.RateLimiting.RateLimitChecker.check_http_limit(tenant_id) do
      {:ok, :record} -> true
      {:error, :rate_limited, _reason} -> false
    end
  end

  defp get_compiler_options_for_version(tenant_id, version) do
    alias ReactiveProxy.RoutingRules.Storage

    case Storage.get_module(tenant_id, version) do
      {:ok, module_data} when is_map(module_data.metadata) ->
        # Handle both string and atom keys
        options =
          Map.get(module_data.metadata, "compiler_options") ||
            Map.get(module_data.metadata, :compiler_options, %{})

        {:ok, options}

      _ ->
        {:error, :not_found}
    end
  end

  defp apply_routing_rules(request_data, url, tenant_id) do
    # Prepare request for routing engine
    scheme = if(String.starts_with?(url, "https://"), do: "https", else: "http")

    # Build request with scheme first so port extraction can use it
    base_request = %{
      method: request_data.method,
      url: url,
      headers: HttpUtils.normalize_headers(request_data.headers),
      host: HttpUtils.extract_host_from_url(url),
      path: extract_path_from_uri(request_data.uri),
      query_string: extract_query_from_uri(request_data.uri),
      scheme: scheme,
      client_ip: request_data.client_ip,
      request_id: request_data[:request_id] || HttpUtils.generate_request_id(),
      tenant_id: tenant_id
    }

    # Add port with proper default based on scheme
    request = Map.put(base_request, :port, HttpUtils.extract_port_from_request(base_request))

    # Apply routing rules through the engine
    case ReactiveProxy.Proxy.RoutingRuleEngine.apply_rules(request, tenant_id) do
      {:ok, transformed, matching_rules} ->
        # Extract configuration overrides from first matching rule
        rule_overrides = extract_rule_overrides(matching_rules)

        # Update request_data with transformations
        request_data
        |> Map.merge(%{
          headers: transformed.headers,
          path: transformed.path,
          transformed_url: transformed.url,
          original_url: url,
          routing_rules_applied: matching_rules != [],
          matching_rules: matching_rules,
          request_id: request.request_id,
          # Configuration overrides from rule metadata
          rule_overrides: rule_overrides,
          # Pass through compiled rules tracking fields
          compiled_rules_version: transformed[:compiled_rules_version],
          rule_evaluation_time_us: transformed[:rule_evaluation_time_us],
          rule_evaluation_mode: transformed[:rule_evaluation_mode],
          # Pass through the record_execution flag
          record_execution: transformed[:record_execution]
        })
        |> update_uri_from_transformed(transformed)

      {:error, reason} ->
        Logger.warning("Failed to apply routing rules: #{inspect(reason)}")
        request_data
    end
  rescue
    error ->
      Logger.error("Error applying routing rules: #{inspect(error)}")
      request_data
  end

  defp update_uri_from_transformed(request_data, transformed) do
    # Update the URI if the host or path changed
    cond do
      # Check if URL was transformed
      transformed[:url] && transformed.url != request_data[:original_url] ->
        uri = URI.parse(transformed.url)

        # Reconstruct the URI in the format expected by the proxy, preserving query string
        path_with_query =
          if uri.query do
            "#{uri.path || "/"}?#{uri.query}"
          else
            uri.path || "/"
          end

        new_uri = {:abs_path, path_with_query}

        Map.put(request_data, :uri, new_uri)

      # Check if only path was transformed
      transformed[:path] && transformed.path != extract_path_from_uri(request_data.uri) ->
        # Update the URI with the new path while preserving query string if any
        query = extract_query_from_uri(request_data.uri)
        new_path = if query, do: "#{transformed.path}?#{query}", else: transformed.path
        Map.put(request_data, :uri, {:abs_path, new_path})

      true ->
        request_data
    end
  end

  defp extract_query_from_uri({:abs_path, path}) do
    # Extract query string from path if present
    case String.split(path, "?", parts: 2) do
      [_path_only, query] -> query
      [_path_only] -> nil
    end
  end

  defp extract_query_from_uri({:absoluteURI, _, _, _, path}) do
    # Extract query string from absoluteURI path if present
    case String.split(path, "?", parts: 2) do
      [_path_only, query] -> query
      [_path_only] -> nil
    end
  end

  defp extract_query_from_uri(_), do: nil

  defp generate_request_id do
    HttpUtils.generate_request_id()
  end

  # Rule override extraction and parsing helpers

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

  defp maybe_add_override(opts, _key, nil), do: opts
  defp maybe_add_override(opts, key, value), do: Keyword.put(opts, key, value)

  defp parse_retry_policy(nil), do: nil
  defp parse_retry_policy("disabled"), do: :disabled
  defp parse_retry_policy("safe"), do: :safe
  defp parse_retry_policy("idempotent"), do: :idempotent
  defp parse_retry_policy("all_methods"), do: :all_methods
  defp parse_retry_policy(_), do: nil

  defp parse_timeout(nil), do: nil

  defp parse_timeout(value) when is_integer(value) and value > 0 and value <= 600_000,
    do: value

  defp parse_timeout(value) when is_binary(value) do
    case Integer.parse(value) do
      {timeout, ""} when timeout > 0 and timeout <= 600_000 -> timeout
      _ -> nil
    end
  end

  defp parse_timeout(_), do: nil

  defp parse_protocol(nil), do: nil
  defp parse_protocol("http1_only"), do: :http1_only
  defp parse_protocol("prefer_http2"), do: :prefer_http2
  defp parse_protocol("auto"), do: :auto
  defp parse_protocol(_), do: nil

  defp parse_boolean(nil), do: nil
  defp parse_boolean(true), do: true
  defp parse_boolean(false), do: false
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(_), do: nil

  # Record client-to-proxy SSL handshake errors
  defp record_client_handshake_error(tenant_id, host, port, error_reason, cert_file) do
    {error_type, error_message} = CertificateError.classify_ssl_error(error_reason)

    # Read the certificate PEM if available
    certificate_pem =
      case cert_file do
        nil ->
          nil

        path when is_binary(path) ->
          case File.read(path) do
            {:ok, pem} -> pem
            {:error, _} -> nil
          end

        _ ->
          nil
      end

    attrs = %{
      tenant_id: tenant_id,
      host: host,
      port: port,
      error_direction: :client_handshake,
      error_type: error_type,
      error_message: error_message,
      server_certificate_pem: certificate_pem,
      occurred_at: DateTime.utc_now()
    }

    case CertificateError.create(attrs, authorize?: false, tenant: tenant_id) do
      {:ok, error_record} ->
        Logger.info(
          "[SSL Error] Recorded client handshake error for #{host}:#{port} - #{error_type}"
        )

        # Broadcast to LiveView subscribers via StreamBuffer
        # Ensure tenant_id is a string
        tenant_id_str =
          case tenant_id do
            <<_::128>> -> Ecto.UUID.cast!(tenant_id)
            str when is_binary(str) -> str
          end

        # Build tenant-specific stream type
        stream_type = String.to_atom("certificate_errors_tenant_#{tenant_id_str}")

        ReactiveProxy.StreamBuffer.add_message(
          stream_type,
          {:certificate_error_created, error_record},
          %{tenant_id: tenant_id_str}
        )

        :ok

      {:error, error} ->
        Logger.error("[SSL Error] Failed to record client handshake error: #{inspect(error)}")
        :error
    end
  end

  # Record a mocked exchange to the database
  defp record_mock_exchange(
         request_data,
         response,
         response_time_ms,
         tenant_id,
         user_id,
         mock_response,
         auth_info
       ) do
    Task.start(fn ->
      try do
        # Build the URL from request data
        url = build_url_from_request(request_data)

        # Extract test metadata from mock_response (mock_response is a map, not a struct)
        metadata = Map.get(mock_response, :metadata, %{})
        test_id = Map.get(metadata, :test_id)
        test_execution_id = Map.get(metadata, :test_execution_id)

        # Prepare exchange data
        # Handle streaming bodies - extract text if available, otherwise mark as unavailable
        {request_body, request_body_size} = extract_body_for_recording(request_data[:body])
        {response_body, response_body_size} = extract_body_for_recording(response.body)

        exchange_data = %{
          # Request data
          method: request_data[:method] || "GET",
          url: url,
          request_headers: request_data[:headers] || %{},
          query_params: extract_query_params(request_data),
          request_text_body: request_body,
          request_content_type: get_header(request_data[:headers], "content-type"),
          request_body_size: request_body_size,
          request_storage_type: :inline_text,
          request_is_truncated: false,
          client_ip: request_data[:client_ip],
          user_agent: get_header(request_data[:headers], "user-agent"),
          requested_at: DateTime.utc_now(),
          auth_method: Map.get(auth_info, :auth_method),
          auth_ip: Map.get(auth_info, :auth_ip),

          # Response data
          status_code: response.status,
          response_headers: normalize_headers_for_storage(response.headers),
          response_text_body: response_body,
          response_content_type:
            extract_content_type(get_header(response.headers, "content-type")),
          response_body_size: response_body_size,
          response_storage_type: :inline_text,
          response_is_truncated: false,
          response_time_ms: response_time_ms,
          responded_at: DateTime.utc_now(),

          # Mock/Test tracking
          test_executed: true,
          executed_test_id: test_id,
          test_execution_id: test_execution_id,
          test_assertion_failed: Map.get(metadata, :assertion_failed, false),

          # Protocol data
          client_protocol: request_data[:client_protocol] || "HTTP/1.1",
          protocol_version: format_http_version(request_data[:version] || {1, 1}),
          protocol_negotiated: false,

          # Multitenancy
          tenant_id: tenant_id,
          proxy_user_id: user_id
        }

        # Create the exchange record
        case ReactiveProxy.Proxy.HttpExchange.create(exchange_data,
               actor: :system,
               authorize?: false,
               tenant: tenant_id
             ) do
          {:ok, exchange} ->
            Logger.debug("[Mock] Recorded mocked exchange: #{exchange.id}")

            # Broadcast the complete exchange for real-time UI updates
            # Convert tenant_id to string if it's a binary UUID
            tenant_id_str =
              case tenant_id do
                <<_::128>> -> Ecto.UUID.cast!(tenant_id)
                str when is_binary(str) -> str
              end

            stream_type = String.to_atom("http_exchanges_tenant_#{tenant_id_str}")

            Logger.debug("[Mock] Broadcasting to stream: #{stream_type}")

            # Mocked exchanges are created complete, so we only need to send :new_exchange
            # (not :new_request like normal proxied requests)
            # Use the exchange ID as the temp_request_id since there's no separate request/response flow
            ReactiveProxy.StreamBuffer.add_message(
              stream_type,
              {:new_exchange, exchange.id, exchange},
              %{tenant_id: tenant_id_str}
            )

            Logger.debug("[Mock] Broadcast complete for exchange: #{exchange.id}")

            :ok

          {:error, error} ->
            Logger.error("[Mock] Failed to record mocked exchange: #{inspect(error)}")
            :error
        end
      rescue
        error ->
          Logger.error("[Mock] Exception recording mocked exchange: #{inspect(error)}")
          Logger.error("Stacktrace: #{Exception.format_stacktrace(__STACKTRACE__)}")
          :error
      end
    end)
  end

  defp build_url_from_request(request_data) do
    scheme = request_data[:scheme] || "http"
    host = request_data[:host] || "unknown"
    port = request_data[:port]
    path = request_data[:path] || "/"
    query_string = request_data[:query_string] || ""

    # Build base URL
    url =
      if port && port != 80 && port != 443 do
        "#{scheme}://#{host}:#{port}#{path}"
      else
        "#{scheme}://#{host}#{path}"
      end

    # Add query string if present
    if query_string != "" do
      "#{url}?#{query_string}"
    else
      url
    end
  end

  defp extract_query_params(request_data) do
    query_string = request_data[:query_string] || ""

    if query_string == "" do
      %{}
    else
      ReactiveProxy.Proxy.HttpUtils.parse_query_string(query_string)
    end
  end

  defp get_header(headers, header_name) when is_map(headers) do
    # Headers can be in different cases, so normalize
    normalized_headers =
      headers
      |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
      |> Map.new()

    Map.get(normalized_headers, String.downcase(header_name))
  end

  defp get_header(_, _), do: nil

  defp format_http_version({major, minor}), do: "HTTP/#{major}.#{minor}"
  defp format_http_version(_), do: "HTTP/1.1"

  defp normalize_headers_for_storage(headers) when is_map(headers) do
    # Ensure all header values are strings, not lists
    headers
    |> Enum.map(fn {k, v} ->
      value =
        case v do
          # Take first value if it's a list
          [first | _] -> first
          val when is_binary(val) -> val
          _ -> to_string(v)
        end

      {k, value}
    end)
    |> Map.new()
  end

  defp normalize_headers_for_storage(headers), do: headers

  # Helper to extract body content for recording, handling streaming bodies
  defp extract_body_for_recording(body) when is_binary(body) do
    {body, byte_size(body)}
  end

  defp extract_body_for_recording({:stream, _type, _stream_data}) do
    # Streaming body - cannot be recorded inline
    # The actual body will be saved by the streaming collector
    {nil, 0}
  end

  defp extract_body_for_recording(nil) do
    {nil, 0}
  end

  defp extract_body_for_recording(_other) do
    # Unknown body type
    {nil, 0}
  end

  defp extract_content_type(nil), do: nil
  # Take first if list
  defp extract_content_type([first | _]), do: first
  defp extract_content_type(value) when is_binary(value), do: value
  defp extract_content_type(_), do: nil

  # Build a snapshot of the response for spy test executions
  defp build_response_snapshot_for_spy(response, response_time_ms) when is_map(response) do
    body = Map.get(response, :body) || Map.get(response, "body")
    headers = Map.get(response, :headers) || Map.get(response, "headers") || %{}

    status_code =
      Map.get(response, :status_code) || Map.get(response, "status_code") ||
        Map.get(response, :status) || Map.get(response, "status")

    # Truncate body for snapshot (limit to 10KB)
    truncated_body = truncate_body_for_snapshot(body)

    %{
      status_code: status_code,
      headers: normalize_headers_for_snapshot(headers),
      body: truncated_body,
      body_truncated: is_binary(body) && byte_size(body) > 10_000,
      response_time_ms: response_time_ms,
      timestamp: DateTime.utc_now()
    }
  end

  defp build_response_snapshot_for_spy(_, _), do: %{}

  defp truncate_body_for_snapshot(nil), do: nil
  defp truncate_body_for_snapshot(""), do: ""

  defp truncate_body_for_snapshot(body) when is_binary(body) do
    max_size = 10_000

    if byte_size(body) > max_size do
      String.slice(body, 0, max_size) <> "\n... [truncated]"
    else
      body
    end
  end

  defp truncate_body_for_snapshot(_), do: nil

  defp normalize_headers_for_snapshot(headers) when is_map(headers), do: headers

  defp normalize_headers_for_snapshot(headers) when is_list(headers) do
    Enum.into(headers, %{}, fn
      {k, v} when is_list(v) -> {to_string(k), Enum.join(v, ", ")}
      {k, v} -> {to_string(k), to_string(v)}
    end)
  end

  defp normalize_headers_for_snapshot(_), do: %{}
end
