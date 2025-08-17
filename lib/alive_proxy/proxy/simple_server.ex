defmodule AliveProxy.Proxy.SimpleServer do
  @moduledoc """
  Simple HTTP proxy server using GenServer and :gen_tcp.
  """

  use GenServer
  require Logger

  @default_port 8080
  @default_backlog 1024
  @default_max_connections 5000
  @default_accept_workers 10
  # 60 seconds idle timeout
  @connection_timeout 60_000
  # 30 seconds for initial request
  @initial_request_timeout 30_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def stop do
    GenServer.call(__MODULE__, :stop)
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
           nodelay: true
         ]) do
      {:ok, listen_socket} ->
        Logger.info("HTTP Proxy server started on port #{port}")

        Logger.info(
          "Configuration: backlog=#{backlog}, max_connections=#{max_connections}, workers=#{accept_workers}"
        )

        # Initialize connection tracking
        :ets.new(:proxy_connections, [:named_table, :public, :set, {:write_concurrency, true}])

        # Start connection cleanup timer
        schedule_connection_cleanup()

        # Start multiple accept workers for better concurrency
        for i <- 1..accept_workers do
          spawn_link(fn ->
            Logger.debug("Starting accept worker #{i}")
            accept_loop(listen_socket, max_connections, i)
          end)
        end

        {:ok,
         %{
           port: port,
           listen_socket: listen_socket,
           max_connections: max_connections,
           active_connections: 0
         }}

      {:error, reason} ->
        Logger.error("Failed to start proxy server: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:stop, _from, %{listen_socket: socket} = state) do
    :gen_tcp.close(socket)
    {:reply, :ok, state}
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

        if length(stale) > 0 do
          Logger.info("Cleaned up #{length(stale)} stale connections")
        end
    end
  end

  # Check if any LiveViews are actively listening (not paused)
  defp should_broadcast?() do
    case Registry.lookup(AliveProxy.LiveViewRegistry, "proxy_monitor") do
      [] ->
        false

      listeners ->
        Enum.any?(listeners, fn {_pid, %{paused: paused}} -> !paused end)
    end
  end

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

          # Handle connection in separate process with proper socket ownership transfer
          handler_pid =
            spawn(fn ->
              # Register this connection
              :ets.insert(:proxy_connections, {connection_id, self(), :os.system_time(:second)})

              try do
                handle_connection(client_socket, connection_id)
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
    Logger.debug("[Conn #{connection_id}] New connection accepted")

    # Set socket timeouts
    :inet.setopts(socket, [{:send_timeout, @connection_timeout}])

    try do
      case parse_request(socket, connection_id) do
        {:ok, request_data} ->
          Logger.debug(
            "[Conn #{connection_id}] Parsed request: #{inspect(request_data, pretty: true)}"
          )

          process_request(socket, request_data, connection_id)

        {:error, :timeout} ->
          Logger.warning("[Conn #{connection_id}] Request timeout")
          send_error_response(socket, 408, "Request Timeout")

        {:error, reason} ->
          Logger.error("[Conn #{connection_id}] Failed to parse request: #{inspect(reason)}")
          send_error_response(socket, 400, "Bad Request")
      end
    after
      :gen_tcp.close(socket)
    end
  end

  defp parse_request(socket, connection_id) do
    with {:ok, request_line} <- read_request_line(socket, connection_id),
         {:ok, headers} <- read_headers(socket, connection_id),
         {:ok, body} <- read_body(socket, headers) do
      {method, uri, version} = parse_request_line(request_line)

      request_data = %{
        method: method,
        uri: uri,
        version: version,
        headers: headers,
        body: body,
        client_ip: get_client_ip(socket)
      }

      {:ok, request_data}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_request_line(socket, connection_id) do
    case :gen_tcp.recv(socket, 0, @initial_request_timeout) do
      {:ok, {:http_request, _method, _uri, _version}} = result ->
        # Set socket to read headers
        :inet.setopts(socket, packet: :httph_bin)
        result

      {:error, :timeout} ->
        Logger.warning("[Conn #{connection_id}] Request line timeout")
        {:error, :timeout}

      error ->
        error
    end
  end

  defp read_headers(socket, connection_id) do
    read_headers_acc(socket, %{}, connection_id)
  end

  defp read_headers_acc(socket, headers, connection_id) do
    case :gen_tcp.recv(socket, 0, 10_000) do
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

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_body(socket, headers) do
    content_length = get_content_length(headers)

    if content_length > 0 do
      :inet.setopts(socket, packet: :raw)
      :gen_tcp.recv(socket, content_length, 10_000)
    else
      {:ok, ""}
    end
  end

  defp parse_request_line({:http_request, method, uri, version}) do
    {to_string(method), uri, version}
  end

  defp process_request(socket, request_data, _connection_id) do
    case request_data.method do
      "CONNECT" ->
        handle_connect_request(socket, request_data)

      _ ->
        handle_http_request(socket, request_data)
    end
  end

  defp handle_connect_request(socket, request_data) do
    request_start_time = System.monotonic_time(:millisecond)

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

    # Check if this host should be ignored (passthrough)
    if should_ignore_host?(host) do
      handle_passthrough_connect(socket, host, port)
    else
      # Check for mock header in CONNECT request
      case AliveProxy.Proxy.MockReplay.check_mock_header(request_data.headers) do
        {:mock, request_id} ->
          Logger.info("🎭 MOCK CONNECT detected for request ID: #{request_id}")
          handle_mocked_connect(socket, request_data, host, port, request_id, request_start_time)

        :no_mock ->
          handle_intercepted_connect(socket, request_data, host, port, request_start_time)
      end
    end
  end

  defp handle_passthrough_connect(socket, host, port) do
    Logger.info("🔓 PASSTHROUGH mode for ignored host: #{host}:#{port}")

    # Connect to upstream server first
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false, packet: :raw]) do
      {:ok, upstream_socket} ->
        # Send 200 Connection established to client
        response = "HTTP/1.1 200 Connection established\r\n\r\n"

        case :gen_tcp.send(socket, response) do
          :ok ->
            Logger.debug("Connected to upstream #{host}:#{port} for passthrough")
            # Set client socket to raw mode for tunneling
            :inet.setopts(socket, packet: :raw, active: false)
            # Simple tunnel without recording or decryption
            tunnel_data(socket, upstream_socket)

          {:error, reason} ->
            Logger.error("Failed to send CONNECT response: #{inspect(reason)}")
            :gen_tcp.close(upstream_socket)
            :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.error("Failed to connect to upstream #{host}:#{port}: #{inspect(reason)}")
        # Send error response to client
        error_response = "HTTP/1.1 502 Bad Gateway\r\n\r\n"
        :gen_tcp.send(socket, error_response)
        :gen_tcp.close(socket)
    end
  end

  defp handle_intercepted_connect(socket, request_data, host, port, request_start_time) do
    # Record the CONNECT request
    {:ok, proxy_request} = record_request(request_data, build_url(request_data))

    Logger.debug("MITM CONNECT to #{host}:#{port} - will terminate SSL")

    # Generate certificate for this domain
    case AliveProxy.SSL.CertificateManager.get_certificate_for_domain(host) do
      {:ok, {_private_key, _certificate}} ->
        Logger.debug("Got certificate for #{host}, setting up SSL termination")

        # Send 200 Connection established
        response = "HTTP/1.1 200 Connection established\r\n\r\n"

        case :gen_tcp.send(socket, response) do
          :ok ->
            Logger.debug("Sent 200 Connection established, starting SSL termination")

            # Don't record response yet - wait to see if SSL handshake succeeds
            # Set socket to raw mode for SSL and ensure we control it
            :inet.setopts(socket, packet: :raw, active: false)
            :gen_tcp.controlling_process(socket, self())

            # Use file paths with wildcard cert names
            # We need to get the cert_name that was used to generate the certificate
            cert_name = AliveProxy.SSL.CertificateManager.get_cert_name_for_host(host)
            cert_file = Path.join("priv/ssl/certs", "#{cert_name}.pem")
            key_file = Path.join("priv/ssl/certs", "#{cert_name}-key.pem")

            handle_ssl_termination(
              socket,
              host,
              port,
              key_file,
              cert_file,
              proxy_request,
              request_start_time
            )

          {:error, reason} ->
            response_time = System.monotonic_time(:millisecond) - request_start_time
            Logger.error("Failed to send CONNECT response: #{inspect(reason)}")
            # Record failed CONNECT response
            record_connect_response_async(
              proxy_request.id,
              502,
              "Failed to send response: #{inspect(reason)}",
              response_time
            )
        end

      {:error, reason} ->
        Logger.error("Failed to get certificate for #{host}: #{reason}")
        response_time = System.monotonic_time(:millisecond) - request_start_time
        # Record failed CONNECT response
        record_connect_response_async(
          proxy_request.id,
          502,
          "Certificate generation failed: #{reason}",
          response_time
        )

        # Fall back to passthrough mode
        handle_passthrough_connect(socket, host, port)
    end
  end

  defp handle_mocked_connect(
         socket,
         request_data,
         host,
         port,
         mock_request_id,
         request_start_time
       ) do
    # Record the CONNECT request
    {:ok, proxy_request} = record_request(request_data, build_url(request_data))

    Logger.info(
      "🎭 MOCK CONNECT to #{host}:#{port} - will terminate SSL without upstream connection"
    )

    # Generate certificate for this domain
    case AliveProxy.SSL.CertificateManager.get_certificate_for_domain(host) do
      {:ok, {_private_key, _certificate}} ->
        Logger.debug(
          "Got certificate for #{host}, setting up SSL termination for mocked requests"
        )

        # Send 200 Connection established
        response = "HTTP/1.1 200 Connection established\r\n\r\n"

        case :gen_tcp.send(socket, response) do
          :ok ->
            Logger.debug("Sent 200 Connection established for mocked connection")

            # Set socket to raw mode for SSL
            :inet.setopts(socket, packet: :raw, active: false)
            :gen_tcp.controlling_process(socket, self())

            # Get certificate files
            cert_name = AliveProxy.SSL.CertificateManager.get_cert_name_for_host(host)
            cert_file = Path.join("priv/ssl/certs", "#{cert_name}.pem")
            key_file = Path.join("priv/ssl/certs", "#{cert_name}-key.pem")

            # Handle SSL termination with mock-only mode
            handle_mocked_ssl_termination(
              socket,
              host,
              port,
              key_file,
              cert_file,
              proxy_request,
              mock_request_id,
              request_start_time
            )

          {:error, reason} ->
            response_time = System.monotonic_time(:millisecond) - request_start_time
            Logger.error("Failed to send CONNECT response for mock: #{inspect(reason)}")

            record_connect_response_async(
              proxy_request.id,
              502,
              "Failed to send response: #{inspect(reason)}",
              response_time
            )
        end

      {:error, reason} ->
        Logger.error("Failed to get certificate for mocked #{host}: #{reason}")
        response_time = System.monotonic_time(:millisecond) - request_start_time

        record_connect_response_async(
          proxy_request.id,
          502,
          "Certificate generation failed: #{reason}",
          response_time
        )

        # Send error to client
        error_response = "HTTP/1.1 502 Bad Gateway\r\n\r\n"
        :gen_tcp.send(socket, error_response)
    end
  end

  defp handle_ssl_termination(
         client_socket,
         host,
         port,
         key_file,
         cert_file,
         proxy_request,
         request_start_time
       ) do
    Logger.info("🔧 Starting SSL MITM termination for #{host} - MUST work for HTTPS")

    # Get the real client IP before SSL conversion
    client_ip = get_client_ip(client_socket)

    # REVERTED: Use file paths for SSL options
    ssl_opts = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.2", :"tlsv1.3"]
    ]

    Logger.debug("SSL options configured for #{host}, attempting direct SSL handshake")

    # DO NOT spawn a separate process - handle SSL in the current process that owns the socket
    try do
      # Step 1: Ensure socket is in the right state for SSL (we already own it)
      :inet.setopts(client_socket, active: false, mode: :binary, packet: :raw)

      # Step 2: Try SSL handshake directly (no ownership transfer needed)
      case :ssl.handshake(client_socket, ssl_opts, 10_000) do
        {:ok, ssl_socket} ->
          Logger.info("🔓 SSL MITM SUCCESS for #{host} - decryption enabled!")

          # Record successful CONNECT response now that SSL handshake succeeded
          response_time = System.monotonic_time(:millisecond) - request_start_time

          record_connect_response_async(
            proxy_request.id,
            200,
            "Connection established",
            response_time
          )

          # Set up for HTTP packet parsing
          :ssl.setopts(ssl_socket, packet: :http_bin, active: false)

          # Handle SSL requests directly in this process, passing real client IP
          handle_ssl_requests(ssl_socket, host, port, client_ip)

        {:error, reason} ->
          response_time = System.monotonic_time(:millisecond) - request_start_time

          # Temporarily muted: Logger.error("SSL handshake failed for #{host}: #{inspect(reason)}")
          # Temporarily muted: Logger.info("Falling back to tunnel mode for #{host}")

          # Record the SSL handshake failure with status 0
          record_connection_failure_async(
            proxy_request,
            "SSL Handshake Failed",
            "#{inspect(reason)}",
            response_time
          )

          fallback_to_tunnel(client_socket, host, port)
      end
    rescue
      error ->
        response_time = System.monotonic_time(:millisecond) - request_start_time

        # Temporarily muted: Logger.error("Exception in SSL termination for #{host}: #{inspect(error)}")

        # Record the SSL termination exception as a connection failure
        record_connection_failure_async(
          proxy_request,
          "SSL Termination Exception",
          "#{inspect(error)}",
          response_time
        )

        fallback_to_tunnel(client_socket, host, port)
    catch
      :exit, reason ->
        Logger.error("Process exit during SSL termination for #{host}: #{inspect(reason)}")
        :gen_tcp.close(client_socket)
        :error
    after
      # Ensure socket is in a clean state if still open
      case :inet.peername(client_socket) do
        {:ok, _} ->
          # Socket is still open, ensure it's in the right mode
          :inet.setopts(client_socket, packet: :raw, mode: :binary, active: false)

        {:error, _} ->
          # Socket is closed, nothing to do
          :ok
      end
    end
  end

  defp handle_mocked_ssl_termination(
         client_socket,
         host,
         port,
         key_file,
         cert_file,
         proxy_request,
         mock_request_id,
         request_start_time
       ) do
    Logger.info(
      "🎭 Starting SSL termination for MOCKED connection to #{host} - NO upstream connection"
    )

    # Get the real client IP before SSL conversion
    client_ip = get_client_ip(client_socket)

    # SSL options with certificate files
    ssl_opts = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.2", :"tlsv1.3"]
    ]

    Logger.debug("SSL options configured for mocked #{host}, attempting SSL handshake")

    try do
      # Ensure socket is in the right state for SSL
      :inet.setopts(client_socket, active: false, mode: :binary, packet: :raw)

      # Try SSL handshake with client
      case :ssl.handshake(client_socket, ssl_opts, 10_000) do
        {:ok, ssl_socket} ->
          Logger.info("🔓 SSL handshake SUCCESS for MOCKED #{host}")

          # Record successful CONNECT response
          response_time = System.monotonic_time(:millisecond) - request_start_time

          record_connect_response_async(
            proxy_request.id,
            200,
            "Connection established (mocked)",
            response_time
          )

          # Set up for HTTP packet parsing
          :ssl.setopts(ssl_socket, packet: :http_bin, active: false)

          # Handle all SSL requests as mocked - never connect to upstream
          handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, mock_request_id)

        {:error, reason} ->
          response_time = System.monotonic_time(:millisecond) - request_start_time
          Logger.error("SSL handshake failed for mocked #{host}: #{inspect(reason)}")

          # Record the SSL handshake failure
          record_connection_failure_async(
            proxy_request,
            "SSL Handshake Failed (Mock)",
            "#{inspect(reason)}",
            response_time
          )

          # Close the connection
          :gen_tcp.close(client_socket)
      end
    rescue
      error ->
        response_time = System.monotonic_time(:millisecond) - request_start_time
        Logger.error("Exception in mocked SSL termination for #{host}: #{inspect(error)}")

        record_connection_failure_async(
          proxy_request,
          "SSL Termination Exception (Mock)",
          "#{inspect(error)}",
          response_time
        )

        :gen_tcp.close(client_socket)
    catch
      :exit, reason ->
        Logger.error("Process exit during mocked SSL termination for #{host}: #{inspect(reason)}")
        :gen_tcp.close(client_socket)
        :error
    end
  end

  # Perform the actual SSL server handshake with multiple approaches

  defp handle_ssl_requests(ssl_socket, host, port, client_ip) do
    case parse_ssl_request(ssl_socket, client_ip) do
      {:ok, request_data} ->
        # Check for mock/replay header first
        case AliveProxy.Proxy.MockReplay.check_mock_header(request_data.headers) do
          {:mock, request_id} ->
            Logger.info("🎭 MOCK HTTPS request for ID: #{request_id}")
            handle_mocked_ssl_request(ssl_socket, request_id, host, port, client_ip)

          :no_mock ->
            # Continue with normal HTTPS request processing
            Logger.info(
              "🔓 INTERCEPTED HTTPS REQUEST: #{request_data.method} #{inspect(request_data.uri)} to #{host} from #{client_ip}"
            )

            # Record the decrypted request (now has real client IP)
            {:ok, proxy_request} = record_decrypted_request(request_data, host, port)

            # Start timing the upstream request
            request_start_time = System.monotonic_time(:millisecond)

            # Make upstream HTTPS request
            case make_upstream_https_request(request_data, host, port) do
              {:ok, {response, retry_count}} ->
                response_time = System.monotonic_time(:millisecond) - request_start_time

                # Enhanced logging for redirects
                if response.status in [301, 302, 303, 307, 308] do
                  location = get_header_value(response.headers, "location")

                  Logger.info(
                    "🔄 REDIRECT #{response.status} from #{host}: #{inspect(request_data.uri)} -> #{location}"
                  )

                  # Check for potential redirect loops
                  check_redirect_loop(request_data, host, location)
                else
                  Logger.info("🔒 UPSTREAM RESPONSE from #{host}: #{response.status}")
                end

                # Record the response
                record_response_async(proxy_request.id, response, response_time, retry_count)

                # Send the response back to client through SSL
                send_ssl_response_to_client(ssl_socket, response)

                # Continue handling more requests on this SSL connection
                handle_ssl_requests(ssl_socket, host, port, client_ip)

              {:error, reason} ->
                response_time = System.monotonic_time(:millisecond) - request_start_time
                Logger.error("Upstream HTTPS request failed for #{host}: #{inspect(reason)}")

                # Record the failed response (502 since we're sending that to the client)
                record_failed_response_async(proxy_request.id, reason, response_time)

                send_ssl_error_response(ssl_socket, 502, "Bad Gateway")
                :ssl.close(ssl_socket)
            end
        end

      {:error, :closed} ->
        Logger.debug("SSL connection closed by client for #{host}")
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

  defp handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, mock_request_id) do
    case parse_ssl_request(ssl_socket, client_ip) do
      {:ok, request_data} ->
        Logger.info(
          "🎭 MOCKED HTTPS REQUEST: #{request_data.method} #{inspect(request_data.uri)} (using mock ID: #{mock_request_id})"
        )

        # Always use the mock request ID from the CONNECT header
        # The actual request might not have the header, so we use the one from CONNECT
        handle_mocked_ssl_request_with_id(ssl_socket, mock_request_id, host, port, client_ip)

      {:error, :closed} ->
        Logger.debug("SSL connection closed by client for mocked #{host}")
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

  defp handle_mocked_ssl_request_with_id(ssl_socket, request_id, host, port, client_ip) do
    Logger.info("🎭 Retrieving mocked response for ID: #{request_id}")

    case AliveProxy.Proxy.MockReplay.get_mocked_response(request_id) do
      {:ok, mock_response} ->
        # Create a Req.Response from the mocked data
        response = AliveProxy.Proxy.MockReplay.create_req_response(mock_response)

        Logger.info(
          "✅ Returning mocked HTTPS response: #{response.status} (no upstream connection)"
        )

        # Send the mocked response through SSL socket
        send_ssl_response_to_client(ssl_socket, response)

        # Continue handling more requests on this SSL connection
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, request_id)

      {:error, :request_not_found, message} ->
        Logger.warning("❌ Mock failed - request not found: #{request_id}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(404, message, request_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, request_id)

      {:error, :response_not_found, message} ->
        Logger.warning("❌ Mock failed - response not found: #{request_id}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(404, message, request_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, request_id)

      {:error, _reason, message} ->
        Logger.error("❌ Mock failed with error: #{message}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(500, message, request_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, request_id)
    end
  end

  defp fallback_to_tunnel(client_socket, host, port) do
    # Fall back to simple tunneling if SSL termination fails
    Logger.debug("Falling back to simple tunnel for #{host}:#{port}")

    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false]) do
      {:ok, upstream_socket} ->
        Logger.debug("Connected to upstream #{host}:#{port}, starting tunnel")
        tunnel_data(client_socket, upstream_socket)

      {:error, tunnel_reason} ->
        Logger.error("Failed to connect to upstream #{host}:#{port}: #{inspect(tunnel_reason)}")
        :gen_tcp.close(client_socket)
    end
  end

  defp handle_http_request(socket, request_data) do
    # Check for mock/replay header first
    case AliveProxy.Proxy.MockReplay.check_mock_header(request_data.headers) do
      {:mock, request_id} ->
        handle_mocked_request(socket, request_id)

      :no_mock ->
        # Continue with normal request processing
        handle_normal_http_request(socket, request_data)
    end
  end

  defp handle_mocked_request(socket, request_id) do
    Logger.info("🎭 MOCK request for ID: #{request_id}")

    case AliveProxy.Proxy.MockReplay.get_mocked_response(request_id) do
      {:ok, mock_response} ->
        # Create a Req.Response from the mocked data
        response = AliveProxy.Proxy.MockReplay.create_req_response(mock_response)

        Logger.info(
          "✅ Returning mocked response: #{response.status} for request ID: #{request_id}"
        )

        # Send the mocked response to client
        send_response_to_client(socket, response)

      {:error, :request_not_found, message} ->
        Logger.warning("❌ Mock failed - request not found: #{request_id}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(404, message, request_id)

        send_response_to_client(socket, error_response)

      {:error, :response_not_found, message} ->
        Logger.warning("❌ Mock failed - response not found: #{request_id}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(404, message, request_id)

        send_response_to_client(socket, error_response)

      {:error, _reason, message} ->
        Logger.error("❌ Mock failed with error: #{message}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(500, message, request_id)

        send_response_to_client(socket, error_response)
    end
  end

  defp handle_mocked_ssl_request(ssl_socket, request_id, host, port, client_ip) do
    Logger.info("🎭 MOCK HTTPS request for ID: #{request_id}")

    case AliveProxy.Proxy.MockReplay.get_mocked_response(request_id) do
      {:ok, mock_response} ->
        # Create a Req.Response from the mocked data
        response = AliveProxy.Proxy.MockReplay.create_req_response(mock_response)

        Logger.info(
          "✅ Returning mocked HTTPS response: #{response.status} for request ID: #{request_id}"
        )

        # Send the mocked response through SSL socket
        send_ssl_response_to_client(ssl_socket, response)

        # Continue handling more requests on this SSL connection
        handle_ssl_requests(ssl_socket, host, port, client_ip)

      {:error, :request_not_found, message} ->
        Logger.warning("❌ Mock failed - request not found: #{request_id}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(404, message, request_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests on this SSL connection
        handle_ssl_requests(ssl_socket, host, port, client_ip)

      {:error, :response_not_found, message} ->
        Logger.warning("❌ Mock failed - response not found: #{request_id}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(404, message, request_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests on this SSL connection
        handle_ssl_requests(ssl_socket, host, port, client_ip)

      {:error, _reason, message} ->
        Logger.error("❌ Mock failed with error: #{message}")

        error_response =
          AliveProxy.Proxy.MockReplay.create_error_response(500, message, request_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests on this SSL connection
        handle_ssl_requests(ssl_socket, host, port, client_ip)
    end
  end

  defp handle_normal_http_request(socket, request_data) do
    url = build_url(request_data)

    # Extract host from URL to check if it should be ignored
    host = extract_host_from_url(url)

    if should_ignore_host?(host) do
      # For ignored hosts, just forward the request without recording
      handle_passthrough_http(socket, request_data, url)
    else
      # Normal processing with recording
      request_start_time = System.monotonic_time(:millisecond)

      # Record the request
      {:ok, request} = record_request(request_data, url)

      # Make upstream request
      case make_upstream_request(request_data, url) do
        {:ok, {response, retry_count}} ->
          response_time = System.monotonic_time(:millisecond) - request_start_time

          # Enhanced logging for redirects
          if response.status in [301, 302, 303, 307, 308] do
            location = get_header_value(response.headers, "location")
            Logger.info("🔄 REDIRECT #{response.status}: #{url} -> #{location}")

            # Check for potential redirect loops
            host = extract_host_from_url(url)
            check_redirect_loop(request_data, host, location)
          end

          # Record the response
          record_response_async(request.id, response, response_time, retry_count)

          # Send response back to client
          send_response_to_client(socket, response)

        {:error, reason} ->
          response_time = System.monotonic_time(:millisecond) - request_start_time
          Logger.error("Failed to make upstream request: #{inspect(reason)}")

          # Record the failed response (502 with error details)
          record_failed_response_async(request.id, reason, response_time)

          send_error_response(socket, 502, "Bad Gateway")
      end
    end
  end

  defp handle_passthrough_http(socket, request_data, url) do
    Logger.info("🔓 PASSTHROUGH HTTP request to ignored host: #{url}")

    # Make upstream request without recording
    case make_upstream_request(request_data, url) do
      {:ok, {response, _retry_count}} ->
        # Send response back to client without recording
        send_response_to_client(socket, response)

      {:error, reason} ->
        Logger.error("Failed to make passthrough request: #{inspect(reason)}")
        send_error_response(socket, 502, "Bad Gateway")
    end
  end

  defp build_url(request_data) do
    case request_data.uri do
      {:absoluteURI, scheme, host, port, path} ->
        port_str = if port == :undefined, do: "", else: ":#{port}"
        "#{scheme}://#{host}#{port_str}#{path}"

      {:abs_path, path} ->
        host = Map.get(request_data.headers, "Host", "localhost")
        "http://#{host}#{path}"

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
          host = Map.get(request_data.headers, "Host", "localhost")
          "http://#{host}#{uri_str}"
        end
    end
  end

  defp make_upstream_request(request_data, url) do
    headers = Map.to_list(request_data.headers)

    # Remove hop-by-hop headers
    headers =
      Enum.reject(headers, fn {key, _value} ->
        String.downcase(key) in ["connection", "proxy-connection", "upgrade", "te"]
      end)

    options = [
      body: request_data.body,
      headers: headers,
      # 10 second timeout
      receive_timeout: 10_000,
      # Use simple retry with logging
      retry: :safe_transient,
      max_retries: 3,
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

    try do
      case apply(Req, String.to_atom(method), [url, options]) do
        {:ok, %Req.Response{} = response} ->
          # For now, set retry_count to 0 - we'll see retries in logs
          {:ok, {response, 0}}

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      error ->
        {:error, error}
    end
  end

  defp send_response_to_client(socket, %Req.Response{} = response) do
    # Send status line
    status_line = "HTTP/1.1 #{response.status} #{get_status_text(response.status)}\r\n"
    :gen_tcp.send(socket, status_line)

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
        :gen_tcp.send(socket, header_line)
      end)
    end)

    # Add Content-Length header
    content_length_line = "Content-Length: #{byte_size(body_binary)}\r\n"
    :gen_tcp.send(socket, content_length_line)

    # End headers
    :gen_tcp.send(socket, "\r\n")

    # Send body
    if byte_size(body_binary) > 0 do
      :gen_tcp.send(socket, body_binary)
    end
  end

  defp send_error_response(socket, status_code, status_text) do
    response =
      "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
        "Content-Length: 0\r\n" <>
        "\r\n"

    :gen_tcp.send(socket, response)
  end

  defp tunnel_data(client_socket, upstream_socket) do
    parent = self()

    pid1 =
      spawn_link(fn ->
        tunnel_loop(client_socket, upstream_socket, parent, :client_to_upstream)
      end)

    pid2 =
      spawn_link(fn ->
        tunnel_loop(upstream_socket, client_socket, parent, :upstream_to_client)
      end)

    # Wait for one of the tunnels to close
    receive do
      {:tunnel_closed, _direction, _reason} ->
        # Close both sockets
        :gen_tcp.close(client_socket)
        :gen_tcp.close(upstream_socket)
        :ok
    after
      # 5 minute timeout
      300_000 ->
        Process.exit(pid1, :kill)
        Process.exit(pid2, :kill)
        :gen_tcp.close(client_socket)
        :gen_tcp.close(upstream_socket)
    end
  end

  defp tunnel_loop(from_socket, to_socket, parent, direction) do
    case :gen_tcp.recv(from_socket, 0, 30_000) do
      {:ok, data} ->
        case :gen_tcp.send(to_socket, data) do
          :ok ->
            tunnel_loop(from_socket, to_socket, parent, direction)

          {:error, reason} ->
            Logger.debug("Tunnel send failed (#{direction}): #{inspect(reason)}")
            send(parent, {:tunnel_closed, direction, reason})
        end

      {:error, reason} ->
        Logger.debug("Tunnel recv failed (#{direction}): #{inspect(reason)}")
        send(parent, {:tunnel_closed, direction, reason})
    end
  end

  defp record_request(request_data, url) do
    # Extract query parameters from URL and get clean URL
    {query_params, clean_url} = extract_query_params_and_clean_url(url)

    # Create a unique record ID for body storage
    record_id = Ecto.UUID.generate()

    # Handle body storage using the new system
    body_storage_result =
      case request_data.body do
        nil ->
          create_empty_body_storage_result()

        "" ->
          create_empty_body_storage_result()

        body when is_binary(body) ->
          content_type =
            AliveProxy.ContentTypeDetector.detect_content_type(request_data.headers, body)

          AliveProxy.BodyStorage.store_body(body, content_type, record_id, request_data.headers)

        other ->
          # Convert other types to string
          body_string = inspect(other)
          AliveProxy.BodyStorage.store_body(body_string, "text/plain", record_id, %{})
      end

    attrs =
      case body_storage_result do
        {:ok, storage_result} ->
          storage_attrs = convert_storage_result_to_db_attrs(storage_result)

          %{
            method: request_data.method,
            url: clean_url,
            headers: request_data.headers,
            query_params: query_params,
            client_ip: request_data.client_ip,
            user_agent: Map.get(request_data.headers, "User-Agent"),
            requested_at: DateTime.utc_now()
          }
          |> Map.merge(storage_attrs)

        {:error, reason} ->
          # Fallback to empty body if storage fails
          Logger.error("Body storage failed for request: #{inspect(reason)}")

          %{
            method: request_data.method,
            url: clean_url,
            headers: request_data.headers,
            query_params: query_params,
            text_body: "[Body storage error: #{inspect(reason)}]",
            binary_body: nil,
            body_file_path: nil,
            content_type: "text/plain",
            body_size: 0,
            storage_type: :inline_text,
            is_truncated: false,
            client_ip: request_data.client_ip,
            user_agent: Map.get(request_data.headers, "User-Agent"),
            requested_at: DateTime.utc_now()
          }
      end

    case AliveProxy.Proxy.ProxyRequest.create(attrs) do
      {:ok, request} = result ->
        # Send to message buffer GenServer instead of PubSub
        Phoenix.PubSub.broadcast(AliveProxy.PubSub, "proxy:requests", {:new_request, request})

        result

      error ->
        error
    end
  end

  defp record_failed_response_async(request_id, error_reason, response_time_ms) do
    Task.start(fn ->
      try do
        # Create a unique record ID for body storage
        record_id = Ecto.UUID.generate()
        error_message = "Upstream request failed: #{inspect(error_reason)}"

        # Store error message using new body storage system
        {:ok, storage_result} =
          AliveProxy.BodyStorage.store_body(error_message, "text/plain", record_id, %{})

        storage_attrs = convert_storage_result_to_db_attrs(storage_result)

        attrs =
          %{
            request_id: request_id,
            # Bad Gateway for upstream failures
            status_code: 502,
            headers: %{"x-proxy-error" => "upstream_connection_failed"},
            response_time_ms: response_time_ms,
            # Assume max retries were attempted
            retry_count: 3,
            responded_at: DateTime.utc_now()
          }
          |> Map.merge(storage_attrs)

        case AliveProxy.Proxy.ProxyResponse.create(attrs) do
          {:ok, response} ->
            Logger.debug("Failed response recorded successfully: #{response.id}")

          {:error, reason} ->
            Logger.error("Failed to record failed response: #{inspect(reason)}")
        end
      rescue
        error ->
          Logger.error("Error in record_failed_response_async: #{inspect(error)}")
      end
    end)
  end

  defp record_response_async(request_id, response, response_time_ms, retry_count) do
    Task.start(fn ->
      try do
        # Create a unique record ID for body storage
        record_id = Ecto.UUID.generate()

        # Normalize headers
        normalized_headers =
          Map.new(response.headers, fn
            {key, value} when is_list(value) -> {key, Enum.join(value, "; ")}
            {key, value} -> {key, to_string(value)}
          end)

        # Handle body storage using the new system
        body_storage_result =
          case response.body do
            nil ->
              create_empty_body_storage_result()

            "" ->
              create_empty_body_storage_result()

            body when is_binary(body) ->
              content_type =
                AliveProxy.ContentTypeDetector.detect_content_type(normalized_headers, body)

              AliveProxy.BodyStorage.store_body(body, content_type, record_id, normalized_headers)

            body when is_map(body) or is_list(body) ->
              json_body = Jason.encode!(body)
              AliveProxy.BodyStorage.store_body(json_body, "application/json", record_id, %{})

            body ->
              body_string = to_string(body)
              AliveProxy.BodyStorage.store_body(body_string, "text/plain", record_id, %{})
          end

        attrs =
          case body_storage_result do
            {:ok, storage_result} ->
              storage_attrs = convert_storage_result_to_db_attrs(storage_result)

              %{
                request_id: request_id,
                status_code: response.status,
                headers: normalized_headers,
                response_time_ms: response_time_ms,
                retry_count: retry_count,
                responded_at: DateTime.utc_now()
              }
              |> Map.merge(storage_attrs)

            {:error, reason} ->
              # Fallback to empty body if storage fails
              Logger.error("Body storage failed for response: #{inspect(reason)}")

              %{
                request_id: request_id,
                status_code: response.status,
                headers: normalized_headers,
                text_body: "[Body storage error: #{inspect(reason)}]",
                binary_body: nil,
                body_file_path: nil,
                content_type: "text/plain",
                body_size: 0,
                storage_type: :inline_text,
                is_truncated: false,
                response_time_ms: response_time_ms,
                retry_count: retry_count,
                responded_at: DateTime.utc_now()
              }
          end

        case AliveProxy.Proxy.ProxyResponse.create(attrs) do
          {:ok, response} ->
            Logger.debug("Response recorded successfully: #{response.id}")
            # Fetch the request to include in broadcast
            request =
              case Ash.get(AliveProxy.Proxy.ProxyRequest, request_id,
                     actor: :system,
                     authorize?: false
                   ) do
                {:ok, req} -> req
                _ -> nil
              end

            # Send to message buffer GenServer
            if request do
              Phoenix.PubSub.broadcast(
                AliveProxy.PubSub,
                "proxy:responses",
                {:new_response, request, response}
              )
            end

          {:error, reason} ->
            Logger.error("Failed to record response: #{inspect(reason)}")
        end
      rescue
        error ->
          Logger.error("Error in record_response_async: #{inspect(error)}")
      end
    end)
  end

  defp record_connect_response_async(request_id, status_code, message, response_time_ms) do
    Task.start(fn ->
      try do
        # Create a unique record ID for body storage
        record_id = Ecto.UUID.generate()

        # Store message using new body storage system
        {:ok, storage_result} =
          AliveProxy.BodyStorage.store_body(message, "text/plain", record_id, %{})

        storage_attrs = convert_storage_result_to_db_attrs(storage_result)

        attrs =
          %{
            request_id: request_id,
            status_code: status_code,
            headers: %{"x-proxy-method" => "CONNECT"},
            response_time_ms: response_time_ms,
            retry_count: 0,
            responded_at: DateTime.utc_now()
          }
          |> Map.merge(storage_attrs)

        case AliveProxy.Proxy.ProxyResponse.create(attrs) do
          {:ok, response} ->
            Logger.debug(
              "CONNECT response recorded successfully: #{response.id} (#{status_code})"
            )

            # Fetch the request to include in broadcast
            request =
              case Ash.get(AliveProxy.Proxy.ProxyRequest, request_id,
                     actor: :system,
                     authorize?: false
                   ) do
                {:ok, req} -> req
                _ -> nil
              end

            # Broadcast the new CONNECT response with request data only if there are active listeners
            if request && should_broadcast?() do
              Phoenix.PubSub.broadcast(
                AliveProxy.PubSub,
                "proxy_monitor",
                {:new_response, request, response}
              )
            end

          {:error, reason} ->
            Logger.error("Failed to record CONNECT response: #{inspect(reason)}")
        end
      rescue
        error ->
          Logger.error("Error in record_connect_response_async: #{inspect(error)}")
      end
    end)
  end

  defp record_connection_failure_async(proxy_request, error_type, error_details, response_time_ms) do
    Task.start(fn ->
      try do
        # Create a unique record ID for body storage
        record_id = Ecto.UUID.generate()

        # Create structured error message for the body
        error_body = """
        [Proxy Connection Error]
        Type: #{error_type}
        Reason: #{error_details}
        Duration: #{response_time_ms}ms
        Details: No HTTP response was sent to the client
        """

        # Store error message using body storage system
        {:ok, storage_result} =
          AliveProxy.BodyStorage.store_body(error_body, "text/plain", record_id, %{})

        # Map storage result fields to ProxyResponse field names
        body_attrs = %{
          storage_type: storage_result.storage_type,
          content_type: storage_result.content_type,
          body_size: storage_result.size,
          body_file_path: storage_result.file_path,
          is_truncated: storage_result.is_truncated
        }

        # Add the appropriate body field based on storage type
        body_attrs =
          case storage_result.storage_type do
            :inline_text -> Map.put(body_attrs, :text_body, storage_result.content)
            :inline_binary -> Map.put(body_attrs, :binary_body, storage_result.content)
            :file -> body_attrs
          end

        # Create response record with status 0
        attrs =
          %{
            request_id: proxy_request.id,
            # Status 0 indicates connection failure - no HTTP response sent
            status_code: 0,
            # Empty headers - nothing was sent to client
            headers: %{},
            response_time_ms: response_time_ms,
            retry_count: 0,
            responded_at: DateTime.utc_now()
          }
          |> Map.merge(body_attrs)

        case AliveProxy.Proxy.ProxyResponse.create(attrs) do
          {:ok, response} ->
            Logger.info("Recorded connection failure for request #{proxy_request.id}")

            # Send to message buffer GenServer
            Phoenix.PubSub.broadcast(
              AliveProxy.PubSub,
              "proxy:responses",
              {:new_response, proxy_request, response}
            )

          {:error, reason} ->
            Logger.error("Failed to record connection failure: #{inspect(reason)}")
        end
      rescue
        error ->
          Logger.error("Error in record_connection_failure_async: #{inspect(error)}")
      end
    end)
  end

  defp get_client_ip(socket) do
    case :inet.peername(socket) do
      {:ok, {ip, _port}} ->
        ip |> :inet.ntoa() |> to_string()

      {:error, _reason} ->
        "unknown"
    end
  end

  defp get_content_length(headers) do
    case Map.get(headers, "Content-Length") do
      nil -> 0
      value -> String.to_integer(value)
    end
  end

  defp extract_query_params_and_clean_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{query: nil} = uri ->
        clean_url = URI.to_string(%{uri | query: nil, fragment: nil})
        {%{}, clean_url}

      %URI{query: query} = uri when is_binary(query) ->
        query_params =
          try do
            URI.decode_query(query)
          rescue
            _error -> %{}
          end

        clean_url = URI.to_string(%{uri | query: nil, fragment: nil})
        {query_params, clean_url}

      _other ->
        {%{}, url}
    end
  end

  defp extract_query_params_and_clean_url(_url), do: {%{}, ""}

  # SSL-specific helper functions

  defp parse_ssl_request(ssl_socket, client_ip) do
    case :ssl.recv(ssl_socket, 0, 5_000) do
      {:ok, {:http_request, method, uri, version}} ->
        # Set socket to read headers
        :ssl.setopts(ssl_socket, packet: :httph_bin)

        case read_ssl_headers(ssl_socket) do
          {:ok, headers} ->
            case read_ssl_body(ssl_socket, headers) do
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
        :ssl.setopts(ssl_socket, packet: :raw)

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
        Logger.warning("HTTP parser failed, attempting raw parse: #{inspect(raw_request)}")
        # For http_error, we should try the complete parser if it looks like a full request
        if String.contains?(raw_request, "\r\n") do
          parse_complete_raw_http_request(raw_request, client_ip)
        else
          parse_raw_http_request(raw_request, client_ip)
        end

      {:ok, raw_data} when is_binary(raw_data) ->
        # Got raw binary data instead of parsed HTTP - parse it manually
        Logger.warning("Received raw HTTP data, parsing manually")
        parse_complete_raw_http_request(raw_data, client_ip)

      {:error, :closed} ->
        {:error, :closed}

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
    case :ssl.recv(ssl_socket, 0, 5_000) do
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

  defp read_ssl_body(ssl_socket, headers) do
    content_length = get_content_length(headers)

    if content_length > 0 do
      :ssl.setopts(ssl_socket, packet: :raw)
      :ssl.recv(ssl_socket, content_length, 10_000)
    else
      {:ok, ""}
    end
  end

  defp make_upstream_https_request(request_data, host, port) do
    # Build the full URL for the upstream request - handle URI tuple properly
    path =
      case request_data.uri do
        {:abs_path, path} -> path
        {:absoluteURI, _scheme, _host, _port, path} -> path
        uri when is_binary(uri) -> uri
        other -> to_string(other)
      end

    url = "https://#{host}:#{port}#{path}"
    Logger.debug("Making upstream HTTPS request to: #{url}")

    # Use our existing make_upstream_request function
    make_upstream_request(request_data, url)
  end

  defp record_decrypted_request(request_data, host, port) do
    # Handle URI tuple properly for URL building
    path =
      case request_data.uri do
        {:abs_path, path} -> path
        {:absoluteURI, _scheme, _host, _port, path} -> path
        uri when is_binary(uri) -> uri
        other -> to_string(other)
      end

    url = "https://#{host}:#{port}#{path}"

    # Extract query parameters from URL and get clean URL
    {query_params, clean_url} = extract_query_params_and_clean_url(url)

    # Create a unique record ID for body storage
    record_id = Ecto.UUID.generate()

    # Handle body storage using the new system
    body_storage_result =
      case request_data.body do
        nil ->
          create_empty_body_storage_result()

        "" ->
          create_empty_body_storage_result()

        body when is_binary(body) ->
          content_type =
            AliveProxy.ContentTypeDetector.detect_content_type(request_data.headers, body)

          AliveProxy.BodyStorage.store_body(body, content_type, record_id, request_data.headers)

        other ->
          # Convert other types to string
          body_string = inspect(other)
          AliveProxy.BodyStorage.store_body(body_string, "text/plain", record_id, %{})
      end

    attrs =
      case body_storage_result do
        {:ok, storage_result} ->
          storage_attrs = convert_storage_result_to_db_attrs(storage_result)

          %{
            method: request_data.method,
            url: clean_url,
            headers: request_data.headers,
            query_params: query_params,
            # Use real client IP from request_data
            client_ip: request_data.client_ip,
            user_agent: Map.get(request_data.headers, "User-Agent"),
            requested_at: DateTime.utc_now()
          }
          |> Map.merge(storage_attrs)

        {:error, reason} ->
          # Fallback to empty body if storage fails
          Logger.error("Body storage failed for decrypted request: #{inspect(reason)}")

          %{
            method: request_data.method,
            url: clean_url,
            headers: request_data.headers,
            query_params: query_params,
            text_body: "[Body storage error: #{inspect(reason)}]",
            binary_body: nil,
            body_file_path: nil,
            content_type: "text/plain",
            body_size: 0,
            storage_type: :inline_text,
            is_truncated: false,
            # Use real client IP from request_data
            client_ip: request_data.client_ip,
            user_agent: Map.get(request_data.headers, "User-Agent"),
            requested_at: DateTime.utc_now()
          }
      end

    case AliveProxy.Proxy.ProxyRequest.create(attrs) do
      {:ok, request} = result ->
        # Send to message buffer GenServer instead of PubSub
        Phoenix.PubSub.broadcast(AliveProxy.PubSub, "proxy:requests", {:new_request, request})

        result

      error ->
        error
    end
  end

  defp send_ssl_response_to_client(ssl_socket, %Req.Response{} = response) do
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
    content_length_line = "Content-Length: #{byte_size(body_binary)}\r\n"
    :ssl.send(ssl_socket, content_length_line)

    # End headers
    :ssl.send(ssl_socket, "\r\n")

    # Send body
    if byte_size(body_binary) > 0 do
      :ssl.send(ssl_socket, body_binary)
    end
  end

  defp send_ssl_error_response(ssl_socket, status_code, status_text) do
    response =
      "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
        "Content-Length: 0\r\n" <>
        "\r\n"

    :ssl.send(ssl_socket, response)
  end

  defp get_status_text(200), do: "OK"
  defp get_status_text(201), do: "Created"
  defp get_status_text(204), do: "No Content"
  defp get_status_text(400), do: "Bad Request"
  defp get_status_text(401), do: "Unauthorized"
  defp get_status_text(403), do: "Forbidden"
  defp get_status_text(404), do: "Not Found"
  defp get_status_text(500), do: "Internal Server Error"
  defp get_status_text(502), do: "Bad Gateway"
  defp get_status_text(503), do: "Service Unavailable"
  defp get_status_text(_), do: "Unknown"

  # Helper functions for body storage conversion

  defp create_empty_body_storage_result do
    {:ok,
     %{
       storage_type: :inline_text,
       content: "",
       file_path: nil,
       content_type: "text/plain",
       size: 0,
       is_truncated: false
     }}
  end

  defp convert_storage_result_to_db_attrs(storage_result) do
    case storage_result.storage_type do
      :inline_text ->
        %{
          text_body: storage_result.content,
          binary_body: nil,
          body_file_path: storage_result.file_path,
          content_type: storage_result.content_type,
          body_size: storage_result.size,
          storage_type: storage_result.storage_type,
          is_truncated: storage_result.is_truncated
        }

      :inline_binary ->
        %{
          text_body: nil,
          binary_body: storage_result.content,
          body_file_path: storage_result.file_path,
          content_type: storage_result.content_type,
          body_size: storage_result.size,
          storage_type: storage_result.storage_type,
          is_truncated: storage_result.is_truncated
        }

      :file ->
        %{
          text_body: nil,
          binary_body: nil,
          body_file_path: storage_result.file_path,
          content_type: storage_result.content_type,
          body_size: storage_result.size,
          storage_type: storage_result.storage_type,
          is_truncated: storage_result.is_truncated
        }
    end
  end

  # Helper functions for ignored hosts

  defp should_ignore_host?(host) when is_binary(host) do
    # Get ignored hosts from cache (no database query!)
    ignored_hosts = AliveProxy.SettingsCache.get_ignored_hosts()

    Logger.debug(
      "Checking if #{host} should be ignored. Ignored hosts: #{inspect(ignored_hosts)}"
    )

    # Check if the host matches any of the ignored patterns
    result =
      Enum.any?(ignored_hosts, fn pattern ->
        match_host_pattern?(host, pattern)
      end)

    Logger.debug("Host #{host} ignored: #{result}")
    result
  end

  defp should_ignore_host?(_), do: false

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

  defp extract_path_from_uri({:abs_path, path}), do: path
  defp extract_path_from_uri({:absoluteURI, _, _, _, path}), do: path
  defp extract_path_from_uri(_), do: "/"

  defp detect_loop_in_chain(chain) when length(chain) < 2, do: false

  defp detect_loop_in_chain(chain) do
    # Check if any location appears multiple times in the chain
    locations = Enum.map(chain, fn {_host, location, _time} -> location end)

    # If we see the same location twice, it's likely a loop
    length(locations) != length(Enum.uniq(locations))
  end
end
