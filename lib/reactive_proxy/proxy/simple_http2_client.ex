defmodule ReactiveProxy.Proxy.SimpleHttp2Client do
  @moduledoc """
  Simple HTTP/2 client using Mint that actually negotiates HTTP/2.
  Uses Http2ConnectionManager for connection reuse with per-tenant isolation.
  """

  require Logger

  def request(method, url, headers, body, opts \\ []) do
    uri = URI.parse(url)
    scheme = if uri.scheme == "https", do: :https, else: :http
    port = uri.port || if scheme == :https, do: 443, else: 80
    path = uri.path || "/"
    path = if uri.query, do: "#{path}?#{uri.query}", else: path

    # Extract tenant_id from opts (defaults to "default" for backward compatibility)
    tenant_id = Keyword.get(opts, :tenant_id, "default")

    # Try HTTP/2 first with connection reuse, fallback to HTTP/1.1 if it fails
    attempt_request_with_fallback(tenant_id, scheme, uri, port, path, method, headers, body, opts)
  end

  defp attempt_request_with_fallback(
         tenant_id,
         scheme,
         uri,
         port,
         path,
         method,
         headers,
         body,
         opts
       ) do
    # Check if user specified protocols preference
    # FORCE HTTP/1 ONLY - DO NOT CHANGE
    protocols = [:http1]

    # First try with HTTP/2 support (unless explicitly disabled)
    conn_opts =
      if scheme == :https do
        base_opts = [
          transport_opts: [
            verify: :verify_none,
            versions: [:"tlsv1.2", :"tlsv1.3"]
          ],
          mode: :active
        ]

        # Add ALPN based on protocol preference
        if protocols == [:http1] do
          # HTTP/1 only - no ALPN or just http/1.1
          Keyword.put(base_opts, :protocols, [:http1])
        else
          # Support HTTP/2 negotiation
          transport_opts = Keyword.get(base_opts, :transport_opts, [])

          transport_opts =
            Keyword.put(transport_opts, :alpn_advertised_protocols, ["h2", "http/1.1"])

          Keyword.put(base_opts, :transport_opts, transport_opts)
        end
      else
        # For HTTP, just use HTTP/1.1
        [mode: :active]
      end

    case do_request_with_reuse(
           tenant_id,
           scheme,
           uri.host,
           port,
           path,
           method,
           headers,
           body,
           opts,
           conn_opts
         ) do
      {:error, %Mint.HTTPError{reason: {:server_closed_request, :protocol_error}}} ->
        # HTTP/2 protocol error - fallback to HTTP/1.1
        Logger.debug("HTTP/2 protocol error for #{uri.host}, falling back to HTTP/1.1")

        conn_opts_http1 =
          if scheme == :https do
            [
              transport_opts: [
                verify: :verify_none,
                versions: [:"tlsv1.2", :"tlsv1.3"]
              ],
              mode: :active,
              protocols: [:http1]
            ]
          else
            [mode: :active]
          end

        do_request(
          tenant_id,
          scheme,
          uri.host,
          port,
          path,
          method,
          headers,
          body,
          opts,
          conn_opts_http1
        )

      other_result ->
        other_result
    end
  end

  # Try to use connection manager for HTTP/2 with connection reuse
  defp do_request_with_reuse(
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts,
         conn_opts
       ) do
    # Try to use the worker-based connection manager if available
    # But don't let it block for too long - fallback quickly if there are issues
    if Code.ensure_loaded?(ReactiveProxy.Proxy.Http2ConnectionManagerV2) &&
         Process.whereis(ReactiveProxy.Proxy.Http2ConnectionManagerV2) do
      try do
        # Use the new worker-based manager with a shorter timeout
        case ReactiveProxy.Proxy.Http2ConnectionManagerV2.request(
               tenant_id,
               scheme,
               host,
               port,
               method,
               path,
               headers,
               body,
               Keyword.put(opts, :conn_opts, conn_opts)
             ) do
          {:ok, response} ->
            {:ok, response}

          {:error, _reason} ->
            # Fallback to creating a new connection
            do_request(
              tenant_id,
              scheme,
              host,
              port,
              path,
              method,
              headers,
              body,
              opts,
              conn_opts
            )
        end
      catch
        :exit, {:timeout, _} ->
          Logger.debug("HTTP/2 connection manager timed out, falling back to direct connection")
          do_request(tenant_id, scheme, host, port, path, method, headers, body, opts, conn_opts)

        :exit, {:noproc, _} ->
          Logger.debug(
            "HTTP/2 connection manager not available, falling back to direct connection"
          )

          do_request(tenant_id, scheme, host, port, path, method, headers, body, opts, conn_opts)
      end
    else
      # Fallback to creating a new connection
      do_request(tenant_id, scheme, host, port, path, method, headers, body, opts, conn_opts)
    end
  end

  defp do_request(tenant_id, scheme, host, port, path, method, headers, body, opts, conn_opts) do
    # Check if we should use HTTP/1 pooling (when protocols are restricted to HTTP/1)
    protocols = Keyword.get(conn_opts, :protocols, [:http2, :http1])

    if protocols == [:http1] && scheme in [:http, :https] do
      # Use Http1PoolManager with Finch for proper connection pooling
      case ReactiveProxy.Proxy.Http1PoolManager.request(
             tenant_id,
             method,
             "#{scheme}://#{host}:#{port}#{path}",
             headers,
             body,
             opts
           ) do
        {:ok, response} ->
          {:ok, response}

        {:error, reason} ->
          Logger.error("HTTP/1 pool request failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      # Use Mint directly for HTTP/2 or when not using pools
      with {:ok, conn} <- Mint.HTTP.connect(scheme, host, port, conn_opts),
           {:ok, conn} <- complete_handshake(conn),
           {:ok, conn, request_ref} <- make_request(conn, method, path, headers, body),
           {:ok, conn, response} <- get_response(conn, request_ref, opts) do
        # Add protocol information to response
        protocol =
          case Mint.HTTP.protocol(conn) do
            :http2 -> "HTTP/2"
            :http1 -> "HTTP/1.1"
            _ -> "HTTP/1.1"
          end

        # Check if HTTP/2 was negotiated via ALPN
        negotiated = Mint.HTTP.protocol(conn) == :http2

        response =
          response
          |> Map.put(:protocol, protocol)
          |> Map.put(:negotiated, negotiated)
          |> Map.put(:alpn_protocol, if(negotiated, do: "h2", else: "http/1.1"))
          |> Map.put(:multiplexed, negotiated)
          |> Map.put(:connection_reused, false)

        # Close the connection since it's not managed by the pool
        Mint.HTTP.close(conn)

        {:ok, response}
      else
        {:error, reason} ->
          Logger.error("HTTP request failed with Mint: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  # Complete any handshaking needed for HTTP/2
  defp complete_handshake(conn) do
    case conn do
      %Mint.HTTP2{state: :handshaking} ->
        # Need to complete HTTP/2 handshake
        complete_http2_handshake(conn)

      _ ->
        # HTTP/1 or already open - no handshake needed
        {:ok, conn}
    end
  end

  defp complete_http2_handshake(conn) do
    # Process messages to complete the handshake
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, _responses} ->
            # Check if we're done handshaking
            case conn do
              %Mint.HTTP2{state: :open} ->
                {:ok, conn}

              %Mint.HTTP2{state: :handshaking} ->
                # Still handshaking, continue
                complete_http2_handshake(conn)

              _ ->
                {:error, :unexpected_state}
            end

          {:error, _conn, reason, _responses} ->
            {:error, reason}

          :unknown ->
            # Not a message for this connection
            complete_http2_handshake(conn)
        end
    after
      1000 ->
        # Timeout waiting for handshake
        {:error, :handshake_timeout}
    end
  end

  defp make_request(conn, method, path, headers, body) do
    # Convert method to uppercase string - Mint.HTTP2 requires string methods
    method_string =
      case method do
        m when is_binary(m) ->
          String.upcase(m)

        :get ->
          "GET"

        :post ->
          "POST"

        :put ->
          "PUT"

        :delete ->
          "DELETE"

        :patch ->
          "PATCH"

        :head ->
          "HEAD"

        :options ->
          "OPTIONS"

        m when is_atom(m) ->
          m |> Atom.to_string() |> String.upcase()
      end

    # Ensure Host header is present
    headers = ensure_host_header(conn, headers)

    # Minimally encode the path - only encode characters that Mint absolutely cannot handle
    # but preserve existing encoding (%, +, etc.)
    safe_path = make_path_safe_for_mint(path)

    # Make the request - always use Mint.HTTP.request which handles both HTTP/1 and HTTP/2
    Mint.HTTP.request(conn, method_string, safe_path, headers, body)
  end

  # Minimally encode path to make it safe for Mint
  # Only encode characters that URI.char_unescaped? returns false for
  # BUT preserve already-encoded sequences (like %20, %2B, etc.)
  defp make_path_safe_for_mint(path) do
    # Fast path: if the path contains no unsafe characters, return as-is
    if path_is_safe?(path) do
      path
    else
      # Characters that URI.char_unescaped? returns false for (must be encoded)
      # Based on testing: { } < > | \ ^ ` space and control characters
      unsafe_chars = [
        # space
        {?\s, "%20"},
        # {
        {?{, "%7B"},
        # }
        {?}, "%7D"},
        # <
        {?<, "%3C"},
        # >
        {?>, "%3E"},
        # |
        {?|, "%7C"},
        # \
        {?\\, "%5C"},
        # ^
        {?^, "%5E"},
        # `
        {?`, "%60"},
        # "
        {?", "%22"},
        # tab
        {?\t, "%09"},
        # newline
        {?\n, "%0A"},
        # carriage return
        {?\r, "%0D"}
      ]

      # Convert to charlist for character-by-character processing
      chars = String.to_charlist(path)

      # Process each character
      result = process_chars_for_mint(chars, [], unsafe_chars)

      # Convert back to string
      IO.iodata_to_binary(result)
    end
  end

  # Quick check if path needs encoding at all
  defp path_is_safe?(path) do
    not String.contains?(path, [
      " ",
      "{",
      "}",
      "<",
      ">",
      "|",
      "\\",
      "^",
      "`",
      "\"",
      "\t",
      "\n",
      "\r"
    ])
  end

  defp process_chars_for_mint([], acc, _unsafe), do: Enum.reverse(acc)

  # Handle percent-encoded sequences - preserve them as-is
  defp process_chars_for_mint([?%, c1, c2 | rest], acc, unsafe)
       when c1 in ?0..?9 or c1 in ?A..?F or
              (c1 in ?a..?f and
                 c2 in ?0..?9) or c2 in ?A..?F or c2 in ?a..?f do
    # Valid percent encoding, keep it
    process_chars_for_mint(rest, [c2, c1, ?% | acc], unsafe)
  end

  # Handle unsafe characters
  defp process_chars_for_mint([char | rest], acc, unsafe) do
    case List.keyfind(unsafe, char, 0) do
      {^char, encoded} ->
        # Unsafe character, add encoded version (as a reversed charlist to maintain order)
        encoded_chars = encoded |> String.to_charlist() |> Enum.reverse()
        process_chars_for_mint(rest, encoded_chars ++ acc, unsafe)

      nil ->
        # Safe character, keep as-is
        process_chars_for_mint(rest, [char | acc], unsafe)
    end
  end

  defp ensure_host_header(conn, headers) do
    # For HTTP/2, we don't add a Host header - Mint handles :authority pseudo-header
    case conn do
      %Mint.HTTP2{} ->
        # Remove any existing host header for HTTP/2 - Mint will add :authority
        Enum.reject(headers, fn {k, _v} ->
          String.downcase(k) == "host"
        end)

      _ ->
        # For HTTP/1, ensure Host header is present
        has_host =
          Enum.any?(headers, fn {k, _v} ->
            String.downcase(k) == "host"
          end)

        if has_host do
          headers
        else
          # Get host and port based on connection type
          {host, port} = get_host_port(conn)

          # Format host header value - don't include port for standard ports
          host_value =
            case port do
              443 -> host
              80 -> host
              _ -> "#{host}:#{port}"
            end

          [{"host", host_value} | headers]
        end
    end
  end

  defp get_host_port(conn) do
    case conn do
      %Mint.HTTP2{hostname: hostname, port: port} ->
        # HTTP/2 connection
        {hostname, port}

      %Mint.HTTP1{host: host, port: port} ->
        # HTTP/1 connection
        {host, port}

      _ ->
        {"localhost", 80}
    end
  end

  defp get_response(conn, request_ref, opts) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    get_response_loop(conn, request_ref, %{}, timeout)
  end

  defp get_response_loop(conn, request_ref, acc, timeout) do
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            case process_responses(responses, request_ref, acc) do
              {:done, response} ->
                {:ok, conn, response}

              {:continue, new_acc} ->
                get_response_loop(conn, request_ref, new_acc, timeout)

              {:error, reason} ->
                {:error, reason}
            end

          {:error, _conn, reason, _responses} ->
            {:error, reason}

          :unknown ->
            get_response_loop(conn, request_ref, acc, timeout)
        end
    after
      timeout ->
        {:error, :timeout}
    end
  end

  defp process_responses(responses, target_ref, acc) do
    Enum.reduce_while(responses, {:continue, acc}, fn
      {:status, ^target_ref, status}, {_, acc} ->
        {:cont, {:continue, Map.put(acc, :status, status)}}

      {:headers, ^target_ref, headers}, {_, acc} ->
        existing_headers = Map.get(acc, :headers, [])
        {:cont, {:continue, Map.put(acc, :headers, existing_headers ++ headers)}}

      {:data, ^target_ref, data}, {_, acc} ->
        body = Map.get(acc, :body, "") <> data
        {:cont, {:continue, Map.put(acc, :body, body)}}

      {:done, ^target_ref}, {_, acc} ->
        response = %{
          status: Map.get(acc, :status),
          headers: Map.get(acc, :headers, []),
          body: Map.get(acc, :body, "")
        }

        {:halt, {:done, response}}

      {:error, ^target_ref, reason}, _ ->
        {:halt, {:error, reason}}

      _, acc ->
        {:cont, acc}
    end)
  end
end
