defmodule App10eProxy.Proxy.SimpleServer do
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
        # Handle connection in separate process
        spawn(fn -> handle_connection(client_socket) end)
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
      {:ok, {:http_request, method, uri, version}} = result ->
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
    host_port = to_string(request_data.uri)
    [host, port_str] = String.split(host_port, ":")
    port = String.to_integer(port_str)

    # Record the CONNECT request
    record_request_async(request_data, build_url(request_data))

    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false]) do
      {:ok, upstream_socket} ->
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        :gen_tcp.send(socket, response)

        # Start tunneling
        tunnel_data(socket, upstream_socket)

      {:error, reason} ->
        Logger.error("Failed to connect to upstream: #{inspect(reason)}")
        send_error_response(socket, 502, "Bad Gateway")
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
      receive_timeout: 10_000,  # 10 second timeout
      # Use simple retry with logging
      retry: :safe_transient,
      max_retries: 3,
      retry_delay: 1000,  # 1 second delay
      retry_log_level: :info  # Log retries so we can see them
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

    # Send headers
    Enum.each(response.headers, fn {key, values} when is_list(values) ->
      Enum.each(values, fn value ->
        header_line = "#{key}: #{value}\r\n"
        :gen_tcp.send(socket, header_line)
      end)
    end)

    # End headers
    :gen_tcp.send(socket, "\r\n")

    # Send body
    if response.body do
      body_binary =
        case response.body do
          binary when is_binary(binary) -> binary
          other -> Jason.encode!(other)
        end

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
    spawn_link(fn -> tunnel_loop(client_socket, upstream_socket) end)
    spawn_link(fn -> tunnel_loop(upstream_socket, client_socket) end)

    # Wait for tunneling to complete
    receive do
      {:tunnel_closed, _reason} -> :ok
    end
  end

  defp tunnel_loop(from_socket, to_socket) do
    case :gen_tcp.recv(from_socket, 0, 30_000) do
      {:ok, data} ->
        case :gen_tcp.send(to_socket, data) do
          :ok ->
            tunnel_loop(from_socket, to_socket)

          {:error, _reason} ->
            :gen_tcp.close(from_socket)
            :gen_tcp.close(to_socket)
        end

      {:error, _reason} ->
        :gen_tcp.close(from_socket)
        :gen_tcp.close(to_socket)
    end
  end

  defp record_request(request_data, url) do
    attrs = %{
      method: request_data.method,
      url: url,
      headers: request_data.headers,
      body: request_data.body,
      client_ip: request_data.client_ip,
      user_agent: Map.get(request_data.headers, "User-Agent"),
      requested_at: DateTime.utc_now()
    }

    App10eProxy.Proxy.ProxyRequest.create(attrs)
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
      100 -> count  # Wait 100ms for any pending retry messages
    end
  end

  defp record_failed_response_async(request_id, error_reason, response_time_ms) do
    Task.start(fn ->
      try do
        attrs = %{
          request_id: request_id,
          status_code: 502,  # Bad Gateway for upstream failures
          headers: %{"x-proxy-error" => "upstream_connection_failed"},
          body: "Upstream request failed: #{inspect(error_reason)}",
          response_time_ms: response_time_ms,
          retry_count: 3,  # Assume max retries were attempted
          responded_at: DateTime.utc_now()
        }

        case App10eProxy.Proxy.ProxyResponse.create(attrs) do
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
        attrs = %{
          request_id: request_id,
          status_code: response.status,
          headers:
            Map.new(response.headers, fn
              {key, value} when is_list(value) -> {key, Enum.join(value, "; ")}
              {key, value} -> {key, to_string(value)}
            end),
          body: case response.body do
            body when is_binary(body) -> body
            body when is_map(body) or is_list(body) -> Jason.encode!(body)
            nil -> ""
            body -> to_string(body)
          end,
          response_time_ms: response_time_ms,
          retry_count: retry_count,
          responded_at: DateTime.utc_now()
        }

        case App10eProxy.Proxy.ProxyResponse.create(attrs) do
          {:ok, response} ->
            Logger.debug("Response recorded successfully: #{response.id}")
          {:error, reason} ->
            Logger.error("Failed to record response: #{inspect(reason)}")
        end
      rescue
        error ->
          Logger.error("Error in record_response_async: #{inspect(error)}")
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
end
