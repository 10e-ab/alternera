defmodule AliveProxy.Proxy.SimpleServer do
  @moduledoc """
  Simple HTTP proxy server using GenServer and :gen_tcp.
  """

  use GenServer
  require Logger

  @default_port 8080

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

    case :gen_tcp.listen(port, [
           :binary,
           active: false,
           reuseaddr: true,
           packet: :http_bin
         ]) do
      {:ok, listen_socket} ->
        Logger.info("HTTP Proxy server started on port #{port}")

        # Start accepting connections
        spawn_link(fn -> accept_loop(listen_socket) end)

        {:ok, %{port: port, listen_socket: listen_socket}}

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
    {:reply, %{port: port, status: :running}, state}
  end

  # Private Functions

  defp accept_loop(listen_socket) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, client_socket} ->
        # Handle connection in separate process with proper socket ownership transfer
        handler_pid = spawn(fn -> handle_connection(client_socket) end)

        # CRITICAL: Transfer socket ownership to the handler process
        case :gen_tcp.controlling_process(client_socket, handler_pid) do
          :ok ->
            Logger.debug("Socket ownership transferred to handler process")

          {:error, reason} ->
            Logger.error("Failed to transfer socket ownership: #{inspect(reason)}")
            :gen_tcp.close(client_socket)
        end

        accept_loop(listen_socket)

      {:error, :closed} ->
        Logger.info("Listen socket closed")

      {:error, reason} ->
        Logger.error("Accept error: #{inspect(reason)}")
        accept_loop(listen_socket)
    end
  end

  defp handle_connection(socket) do
    Logger.debug("New connection accepted")

    try do
      case parse_request(socket) do
        {:ok, request_data} ->
          Logger.debug("Parsed request: #{inspect(request_data, pretty: true)}")
          process_request(socket, request_data)

        {:error, reason} ->
          Logger.error("Failed to parse request: #{inspect(reason)}")
          send_error_response(socket, 400, "Bad Request")
      end
    after
      :gen_tcp.close(socket)
    end
  end

  defp parse_request(socket) do
    with {:ok, request_line} <- read_request_line(socket),
         {:ok, headers} <- read_headers(socket),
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

  defp read_request_line(socket) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, {:http_request, _method, _uri, _version}} = result ->
        # Set socket to read headers
        :inet.setopts(socket, packet: :httph_bin)
        result

      error ->
        error
    end
  end

  defp read_headers(socket) do
    read_headers_acc(socket, %{})
  end

  defp read_headers_acc(socket, headers) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, {:http_header, _, field, _, value}} ->
        field_str =
          case field do
            atom when is_atom(atom) -> Atom.to_string(atom)
            binary when is_binary(binary) -> binary
            other -> to_string(other)
          end

        value_str = to_string(value)
        read_headers_acc(socket, Map.put(headers, field_str, value_str))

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

  defp process_request(socket, request_data) do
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
          [host, port_str] = String.split(host_port, ":")
          {host, String.to_integer(port_str)}

        # Handle other formats
        other ->
          host_port_str = to_string(other)
          [host, port_str] = String.split(host_port_str, ":")
          {host, String.to_integer(port_str)}
      end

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
            response_time = System.monotonic_time(:millisecond) - request_start_time
            Logger.debug("Sent 200 Connection established, starting SSL termination")

            # Record successful CONNECT response
            record_connect_response_async(
              proxy_request.id,
              200,
              "Connection established",
              response_time
            )

            # Set socket to raw mode for SSL and ensure we control it
            :inet.setopts(socket, packet: :raw, active: false)
            :gen_tcp.controlling_process(socket, self())

            # Start SSL termination (decrypt client traffic) - pass file paths
            cert_file = "priv/ssl/certs/#{host}.pem"
            key_file = "priv/ssl/certs/#{host}-key.pem"
            handle_ssl_termination(socket, host, port, key_file, cert_file)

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
        response_time = System.monotonic_time(:millisecond) - request_start_time
        Logger.error("Failed to generate certificate for #{host}: #{inspect(reason)}")
        # Record failed CONNECT response
        record_connect_response_async(
          proxy_request.id,
          502,
          "Certificate error: #{inspect(reason)}",
          response_time
        )

        send_error_response(socket, 502, "Bad Gateway - Certificate Error")
    end
  end

  defp handle_ssl_termination(client_socket, host, port, key_file, cert_file) do
    Logger.info("🔧 Starting SSL MITM termination for #{host} - MUST work for HTTPS")

    # Get the real client IP before SSL conversion
    client_ip = get_client_ip(client_socket)

    # Load the certificate files and create SSL context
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

          # Set up for HTTP packet parsing
          :ssl.setopts(ssl_socket, packet: :http_bin, active: false)

          # Handle SSL requests directly in this process, passing real client IP
          handle_ssl_requests(ssl_socket, host, port, client_ip)

        {:error, reason} ->
          Logger.error("SSL handshake failed for #{host}: #{inspect(reason)}")
          Logger.info("Falling back to tunnel mode for #{host}")
          fallback_to_tunnel(client_socket, host, port)
      end
    rescue
      error ->
        Logger.error("Exception in SSL termination for #{host}: #{inspect(error)}")
        fallback_to_tunnel(client_socket, host, port)
    end
  end

  # Perform the actual SSL server handshake with multiple approaches
  defp perform_ssl_server_handshake(socket, ssl_opts, host) do
    Logger.debug("Trying SSL server handshake with controlling_process for #{host}")

    # CRITICAL: Transfer socket ownership to current process first
    current_pid = self()

    try do
      # Step 1: Transfer socket ownership to this process
      case :gen_tcp.controlling_process(socket, current_pid) do
        :ok ->
          Logger.debug("Socket ownership transferred successfully for #{host}")

          # Step 2: Ensure socket is in the right state for SSL
          :inet.setopts(socket, active: false, mode: :binary, packet: :raw)

          # Step 3: Now try SSL handshake as the socket owner
          case :ssl.handshake(socket, ssl_opts, 10_000) do
            {:ok, ssl_socket} ->
              Logger.info("🔓 SSL handshake SUCCESS with controlling_process for #{host}!")
              {:ok, ssl_socket}

            {:error, reason} ->
              Logger.error(
                "SSL handshake failed after ownership transfer for #{host}: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, ownership_reason} ->
          Logger.error(
            "Failed to transfer socket ownership for #{host}: #{inspect(ownership_reason)}"
          )

          {:error, {:ownership_transfer_failed, ownership_reason}}
      end
    rescue
      error ->
        Logger.error("Exception during socket ownership transfer for #{host}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp try_ssl_socket_creation(socket, ssl_opts, host) do
    Logger.debug("Trying SSL socket creation approach for #{host}")

    # Get socket info
    case :inet.peername(socket) do
      {:ok, {ip, port}} ->
        Logger.debug("Client socket info: #{:inet.ntoa(ip)}:#{port}")

        # Try using ssl connect in server mode
        ssl_opts3 = [
          certfile: Keyword.get(ssl_opts, :certfile),
          keyfile: Keyword.get(ssl_opts, :keyfile),
          mode: :binary,
          active: false,
          packet: 0,
          verify: :verify_none,
          # Explicitly set server mode
          server: true,
          reuseaddr: true
        ]

        case :ssl.connect(socket, ssl_opts3, 10_000) do
          {:ok, ssl_socket} ->
            Logger.debug("SSL socket creation successful for #{host}")
            {:ok, ssl_socket}

          {:error, reason} ->
            Logger.error("All SSL approaches failed for #{host}. Last error: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("Could not get socket info for #{host}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp handle_ssl_requests(ssl_socket, host, port, client_ip) do
    case parse_ssl_request(ssl_socket, client_ip) do
      {:ok, request_data} ->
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
            Logger.info("🔒 UPSTREAM RESPONSE from #{host}: #{response.status}")

            # Record the response
            record_response_async(proxy_request.id, response, response_time, retry_count)

            # Send the response back to client through SSL
            send_ssl_response_to_client(ssl_socket, response)

            # Continue handling more requests on this SSL connection
            handle_ssl_requests(ssl_socket, host, port, client_ip)

          {:error, reason} ->
            Logger.error("Upstream HTTPS request failed for #{host}: #{inspect(reason)}")
            send_ssl_error_response(ssl_socket, 502, "Bad Gateway")
            :ssl.close(ssl_socket)
        end

      {:error, :closed} ->
        Logger.debug("SSL connection closed by client for #{host}")
        :ssl.close(ssl_socket)

      {:error, reason} ->
        Logger.error("Failed to parse SSL request for #{host}: #{inspect(reason)}")
        :ssl.close(ssl_socket)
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
    url = build_url(request_data)
    request_start_time = System.monotonic_time(:millisecond)

    # Record the request
    {:ok, request} = record_request(request_data, url)

    # Make upstream request
    case make_upstream_request(request_data, url) do
      {:ok, {response, retry_count}} ->
        response_time = System.monotonic_time(:millisecond) - request_start_time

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
        # Remove transfer encoding headers (chunked encoding)
        # Keep content-encoding since we're passing compressed body through
        String.downcase(key) in ["transfer-encoding"]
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
        # Broadcast the new request
        Phoenix.PubSub.broadcast(
          AliveProxy.PubSub,
          "proxy_monitor",
          {:new_request, request}
        )

        result

      error ->
        error
    end
  end

  defp record_request_async(request_data, url) do
    Task.start(fn ->
      record_request(request_data, url)
    end)
  end

  defp flush_retry_messages(count) do
    receive do
      {:retry_attempt, _} -> flush_retry_messages(count)
    after
      0 -> count
    end
  end

  defp collect_retry_count(count) do
    receive do
      {:retry_attempt, retry_count} -> collect_retry_count(retry_count)
    after
      # Wait 100ms for any pending retry messages
      100 -> count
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

  defp record_response_async(request_id, response, response_time_ms, retry_count \\ 0) do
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

            # Broadcast the new response with request data
            if request do
              Phoenix.PubSub.broadcast(
                AliveProxy.PubSub,
                "proxy_monitor",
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

            # Broadcast the new CONNECT response with request data
            if request do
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

      error ->
        error
    end
  end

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
        # Broadcast the new request
        Phoenix.PubSub.broadcast(
          AliveProxy.PubSub,
          "proxy_monitor",
          {:new_request, request}
        )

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
        # Remove transfer encoding headers (chunked encoding)
        # Keep content-encoding since we're passing compressed body through
        String.downcase(key) in ["transfer-encoding"]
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
end
