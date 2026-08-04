defmodule ReactiveProxy.SystemTest.Http2Client do
  @moduledoc """
  HTTP/2 client helper for system tests.
  Uses Mint directly to make true HTTP/2 requests through the proxy.

  ## Usage

      # Make an HTTP/2 request through the proxy
      {:ok, response} = Http2Client.request_through_proxy(
        host: "localhost",
        port: 9443,
        path: "/test",
        method: "GET"
      )

      # response is a map with :status, :headers, :body
  """

  require Logger

  alias ReactiveProxy.SystemTest.TestIdentity

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @default_timeout 10_000

  # Identity-aware CONNECT proxy tuple + auth headers (feature 027):
  # in ip mode this binds the client_ip source address and sends no
  # proxy-authorization; in basic mode there is no source bind and the
  # minted Basic credentials ride the CONNECT via Mint's :proxy_headers.
  defp proxy_tuple(client_ip) do
    transport_opts = if client_ip, do: [ip: client_ip], else: []
    {:http, @proxy_host, @proxy_port, [transport_opts: transport_opts]}
  end

  defp default_client_ip, do: TestIdentity.client_ip(:primary)
  defp proxy_auth_headers, do: TestIdentity.proxy_auth_headers(:primary)

  @doc """
  Make an HTTP/2 request through the proxy.

  ## Options
    - `:host` - Target host (required)
    - `:port` - Target port (required)
    - `:path` - Request path (default: "/")
    - `:method` - HTTP method (default: "GET")
    - `:headers` - Additional headers (default: [])
    - `:body` - Request body (default: nil)
    - `:timeout` - Request timeout in ms (default: 10000)
    - `:client_ip` - Source IP for proxy auth (default: TestIdentity.client_ip/1 —
      {127, 0, 0, 3} in ip mode, no bind in basic mode)

  ## Returns
    - `{:ok, %{status: integer, headers: list, body: binary, protocol: atom}}`
    - `{:error, reason}`
  """
  # Large initial window size to minimize flow control cycles for large transfers.
  # Default HTTP/2 window (65535) requires ~160 WINDOW_UPDATE cycles for 10MB,
  # each requiring a round-trip through the proxy handler. A 16MB window size
  # eliminates stream-level flow control for transfers up to 16MB.
  @large_initial_window_size 16_777_216

  def request_through_proxy(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    path = Keyword.get(opts, :path, "/")
    method = Keyword.get(opts, :method, "GET")
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body, nil)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    client_ip = Keyword.get(opts, :client_ip, default_client_ip())

    # Connect through proxy using CONNECT tunnel
    proxy = proxy_tuple(client_ip)

    connect_opts = [
      proxy: proxy,
      proxy_headers: proxy_auth_headers(),
      # Allow both HTTP/2 and HTTP/1.1, preferring HTTP/2
      protocols: [:http2, :http1],
      # Use a large initial window to reduce flow control cycles for large files
      client_settings: [initial_window_size: @large_initial_window_size],
      transport_opts: [
        verify: :verify_none,
        # Skip hostname verification for self-signed certs
        verify_fun: {fn _, _, state -> {:valid, state} end, []},
        # Request HTTP/2 via ALPN if server supports it
        alpn_advertised_protocols: ["h2", "http/1.1"]
      ],
      timeout: timeout
    ]

    case Mint.HTTP.connect(:https, host, port, connect_opts) do
      {:ok, conn} ->
        protocol = if conn.__struct__ == Mint.HTTP2, do: :http2, else: :http1

        case make_request(conn, method, path, headers, body, timeout) do
          {:ok, response} ->
            Mint.HTTP.close(conn)
            {:ok, Map.put(response, :protocol, protocol)}

          {:error, reason} ->
            if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, {:connect_failed, reason}}
    end
  end

  @doc """
  Make multiple concurrent HTTP/2 requests through the proxy on a single connection.
  This tests HTTP/2 multiplexing capabilities.

  ## Options
    - `:host` - Target host (required)
    - `:port` - Target port (required)
    - `:requests` - List of request specs: `[%{path: "/a", method: "GET"}, ...]`
    - `:timeout` - Overall timeout in ms (default: 30000)
    - `:client_ip` - Source IP for proxy auth (default: TestIdentity.client_ip/1 —
      {127, 0, 0, 3} in ip mode, no bind in basic mode)

  ## Returns
    - `{:ok, [%{status: integer, headers: list, body: binary, stream_id: integer}, ...]}`
    - `{:error, reason}`
  """
  def multiplexed_requests(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    requests = Keyword.fetch!(opts, :requests)
    timeout = Keyword.get(opts, :timeout, 30_000)
    client_ip = Keyword.get(opts, :client_ip, default_client_ip())

    proxy = proxy_tuple(client_ip)

    connect_opts = [
      proxy: proxy,
      proxy_headers: proxy_auth_headers(),
      # Force HTTP/2 only for multiplexing tests
      protocols: [:http2],
      transport_opts: [
        verify: :verify_none,
        verify_fun: {fn _, _, state -> {:valid, state} end, []},
        alpn_advertised_protocols: ["h2"]
      ],
      timeout: timeout
    ]

    case Mint.HTTP.connect(:https, host, port, connect_opts) do
      {:ok, conn} ->
        if conn.__struct__ != Mint.HTTP2 do
          Mint.HTTP.close(conn)
          {:error, :not_http2}
        else
          result = send_multiplexed_requests(conn, requests, timeout)
          if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
          result
        end

      {:error, reason} ->
        {:error, {:connect_failed, reason}}
    end
  end

  # HTTP/2 initial flow control window size
  @http2_initial_window_size 65_535

  # Make a single request on a connection
  # For HTTP/2 with large bodies, use streaming to handle flow control
  defp make_request(conn, method, path, headers, body, timeout) when is_binary(body) do
    # Check if this is HTTP/2 with a body that might exceed window size
    is_http2 = conn.__struct__ == Mint.HTTP2
    body_size = byte_size(body)

    # Only use streaming for bodies larger than the initial window size
    if is_http2 and body_size > @http2_initial_window_size do
      # Use streaming mode for HTTP/2 to handle flow control
      make_streaming_request(conn, method, path, headers, body, timeout)
    else
      # For HTTP/1.1, small bodies, or empty bodies, use regular request
      case Mint.HTTP.request(conn, method, path, headers, body) do
        {:ok, conn, ref} ->
          collect_response(conn, ref, timeout)

        {:error, _conn, reason} ->
          {:error, reason}
      end
    end
  end

  defp make_request(conn, method, path, headers, body, timeout) do
    # Non-binary body (nil or other) - use regular request
    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        collect_response(conn, ref, timeout)

      {:error, _conn, reason} ->
        {:error, reason}
    end
  end

  # HTTP/2 streaming request with flow control handling
  # Uses small chunks to avoid exceeding flow control window
  # HTTP/2 max frame size
  @max_chunk_size 16_384

  defp make_streaming_request(conn, method, path, headers, body, timeout) do
    # Open the request in streaming mode
    case Mint.HTTP.request(conn, method, path, headers, :stream) do
      {:ok, conn, ref} ->
        deadline = System.monotonic_time(:millisecond) + timeout

        # Stream the body in small chunks with flow control
        case stream_body_chunks(conn, ref, body, deadline) do
          {:ok, conn} ->
            collect_response(conn, ref, timeout)

          {:error, reason} ->
            {:error, reason}
        end

      {:error, _conn, reason} ->
        {:error, reason}
    end
  end

  # Stream body in small chunks, handling flow control with retries
  defp stream_body_chunks(conn, ref, <<>>, _deadline) do
    # All body data sent, signal end of stream
    case Mint.HTTP.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> {:ok, conn}
      {:error, _conn, reason} -> {:error, reason}
    end
  end

  defp stream_body_chunks(conn, ref, body, deadline) do
    remaining_time = deadline - System.monotonic_time(:millisecond)

    if remaining_time <= 0 do
      {:error, :timeout}
    else
      # Send in small chunks to avoid flow control issues
      chunk_size = min(@max_chunk_size, byte_size(body))
      <<chunk::binary-size(chunk_size), rest::binary>> = body

      case send_chunk_with_flow_control(conn, ref, chunk, deadline) do
        {:ok, conn} ->
          stream_body_chunks(conn, ref, rest, deadline)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Send a single chunk, handling flow control by waiting for WINDOW_UPDATE if needed
  defp send_chunk_with_flow_control(conn, ref, chunk, deadline) do
    case Mint.HTTP.stream_request_body(conn, ref, chunk) do
      {:ok, conn} ->
        {:ok, conn}

      {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, _what, _size}}} ->
        # Flow control window exhausted, wait for WINDOW_UPDATE and retry
        remaining_time = deadline - System.monotonic_time(:millisecond)

        if remaining_time <= 0 do
          {:error, :timeout}
        else
          case wait_for_window_update(conn, min(remaining_time, 5000)) do
            {:ok, conn} ->
              # Retry sending the chunk
              send_chunk_with_flow_control(conn, ref, chunk, deadline)

            {:error, reason} ->
              {:error, reason}
          end
        end

      {:error, _conn, reason} ->
        {:error, reason}
    end
  end

  # Wait for WINDOW_UPDATE frames from the server
  defp wait_for_window_update(_conn, timeout) when timeout <= 0 do
    {:error, :timeout_waiting_for_window_update}
  end

  defp wait_for_window_update(conn, timeout) do
    start = System.monotonic_time(:millisecond)

    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, _responses} ->
            # Processed some frames (possibly WINDOW_UPDATE)
            {:ok, conn}

          {:error, _conn, reason, _responses} ->
            {:error, reason}

          :unknown ->
            # Not a Mint message, keep waiting with remaining time
            elapsed = System.monotonic_time(:millisecond) - start
            wait_for_window_update(conn, timeout - elapsed)
        end
    after
      timeout -> {:error, :timeout_waiting_for_window_update}
    end
  end

  # Collect response for a single request
  defp collect_response(conn, ref, timeout) do
    case collect_response_with_conn(conn, ref, timeout) do
      {:ok, _conn, response} -> {:ok, response}
      {:error, reason} -> {:error, reason}
    end
  end

  # Collect response and return updated connection (needed for sequential requests)
  defp collect_response_with_conn(conn, ref, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_collect_response_with_conn(conn, ref, deadline, %{status: nil, headers: [], body: []})
  end

  defp do_collect_response_with_conn(conn, ref, deadline, response) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      {:error, :timeout}
    else
      receive do
        message ->
          case Mint.HTTP.stream(conn, message) do
            {:ok, conn, responses} ->
              {done, response} = process_responses(responses, ref, response)

              if done do
                {:ok, conn, finalize_response(response)}
              else
                do_collect_response_with_conn(conn, ref, deadline, response)
              end

            {:error, _conn, reason, _responses} ->
              {:error, reason}

            :unknown ->
              do_collect_response_with_conn(conn, ref, deadline, response)
          end
      after
        remaining -> {:error, :timeout}
      end
    end
  end

  defp process_responses(responses, ref, acc) do
    Enum.reduce(responses, {false, acc}, fn response, {done, acc} ->
      case response do
        {:status, ^ref, status} ->
          {done, %{acc | status: status}}

        {:headers, ^ref, headers} ->
          {done, %{acc | headers: acc.headers ++ headers}}

        {:data, ^ref, data} ->
          {done, %{acc | body: [data | acc.body]}}

        {:done, ^ref} ->
          {true, acc}

        _ ->
          {done, acc}
      end
    end)
  end

  defp finalize_response(response) do
    %{
      status: response.status,
      headers: response.headers,
      body: response.body |> Enum.reverse() |> IO.iodata_to_binary()
    }
  end

  # Send multiple requests and collect responses for multiplexing test
  defp send_multiplexed_requests(conn, requests, timeout) do
    # Send all requests first (non-blocking)
    {conn, pending} =
      Enum.reduce(requests, {conn, []}, fn req, {conn, pending} ->
        method = Map.get(req, :method, "GET")
        path = Map.get(req, :path, "/")
        headers = Map.get(req, :headers, [])
        body = Map.get(req, :body, nil)

        case Mint.HTTP.request(conn, method, path, headers, body) do
          {:ok, conn, ref} ->
            # Extract stream_id from ref (Mint uses {:request_ref, stream_id} for HTTP/2)
            stream_id = extract_stream_id(ref)
            {conn, [{ref, stream_id, %{status: nil, headers: [], body: []}} | pending]}

          {:error, conn, _reason} ->
            {conn, pending}
        end
      end)

    # Collect all responses
    deadline = System.monotonic_time(:millisecond) + timeout
    {_conn, results} = collect_multiplexed_responses(conn, pending, deadline)

    {:ok, results}
  end

  defp extract_stream_id(ref) do
    # For HTTP/2, Mint refs are tuples containing the stream ID
    # This is implementation-specific, but generally stream IDs are odd integers
    case ref do
      {_, stream_id} when is_integer(stream_id) -> stream_id
      _ -> nil
    end
  end

  defp collect_multiplexed_responses(conn, pending, deadline) do
    # Check if all done
    all_done = Enum.all?(pending, fn {_ref, _sid, resp} -> resp[:done] end)
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if all_done or remaining <= 0 do
      results =
        Enum.map(pending, fn {_ref, stream_id, resp} ->
          %{
            stream_id: stream_id,
            status: resp.status,
            headers: resp.headers,
            body: resp.body |> Enum.reverse() |> IO.iodata_to_binary()
          }
        end)

      {conn, results}
    else
      receive do
        message ->
          case Mint.HTTP.stream(conn, message) do
            {:ok, conn, responses} ->
              pending = update_pending_responses(pending, responses)
              collect_multiplexed_responses(conn, pending, deadline)

            {:error, conn, _reason, _responses} ->
              {conn, []}

            :unknown ->
              collect_multiplexed_responses(conn, pending, deadline)
          end
      after
        remaining ->
          # Timeout - return what we have
          results =
            Enum.map(pending, fn {_ref, stream_id, resp} ->
              %{
                stream_id: stream_id,
                status: resp.status || 0,
                headers: resp.headers,
                body: resp.body |> Enum.reverse() |> IO.iodata_to_binary()
              }
            end)

          {conn, results}
      end
    end
  end

  defp update_pending_responses(pending, responses) do
    Enum.reduce(responses, pending, fn response, pending ->
      case response do
        {:status, ref, status} ->
          update_pending(pending, ref, fn resp -> %{resp | status: status} end)

        {:headers, ref, headers} ->
          update_pending(pending, ref, fn resp -> %{resp | headers: resp.headers ++ headers} end)

        {:data, ref, data} ->
          update_pending(pending, ref, fn resp -> %{resp | body: [data | resp.body]} end)

        {:done, ref} ->
          update_pending(pending, ref, fn resp -> Map.put(resp, :done, true) end)

        _ ->
          pending
      end
    end)
  end

  defp update_pending(pending, ref, update_fn) do
    Enum.map(pending, fn {r, stream_id, resp} ->
      if r == ref do
        {r, stream_id, update_fn.(resp)}
      else
        {r, stream_id, resp}
      end
    end)
  end

  @doc """
  Make multiple sequential HTTP/2 requests through the proxy on a single connection.
  Each request waits for its response before the next is sent.

  ## Options
    - `:host` - Target host (required)
    - `:port` - Target port (required)
    - `:requests` - List of request specs: `[%{path: "/a", method: "GET"}, ...]`
    - `:timeout` - Per-request timeout in ms (default: 10000)
    - `:client_ip` - Source IP for proxy auth (default: TestIdentity.client_ip/1 —
      {127, 0, 0, 3} in ip mode, no bind in basic mode)

  ## Returns
    - `{:ok, [%{status: integer, headers: list, body: binary, protocol: atom}], conn_info}`
    - `{:error, reason}`
  """
  def sequential_requests(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    requests = Keyword.fetch!(opts, :requests)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    client_ip = Keyword.get(opts, :client_ip, default_client_ip())

    proxy = proxy_tuple(client_ip)

    connect_opts = [
      proxy: proxy,
      proxy_headers: proxy_auth_headers(),
      protocols: [:http2, :http1],
      transport_opts: [
        verify: :verify_none,
        verify_fun: {fn _, _, state -> {:valid, state} end, []},
        alpn_advertised_protocols: ["h2", "http/1.1"]
      ],
      timeout: timeout
    ]

    case Mint.HTTP.connect(:https, host, port, connect_opts) do
      {:ok, conn} ->
        protocol = if conn.__struct__ == Mint.HTTP2, do: :http2, else: :http1

        result = send_sequential_requests(conn, requests, timeout, protocol, [])

        case result do
          {:ok, conn, responses} ->
            Mint.HTTP.close(conn)
            {:ok, responses, %{protocol: protocol, request_count: length(responses)}}

          {:error, conn, reason} ->
            if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, {:connect_failed, reason}}
    end
  end

  defp send_sequential_requests(conn, [], _timeout, _protocol, responses) do
    {:ok, conn, Enum.reverse(responses)}
  end

  defp send_sequential_requests(conn, [req | rest], timeout, protocol, responses) do
    method = Map.get(req, :method, "GET")
    path = Map.get(req, :path, "/")
    headers = Map.get(req, :headers, [])
    body = Map.get(req, :body, nil)

    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        # Use collect_response_with_conn to get the updated connection
        case collect_response_with_conn(conn, ref, timeout) do
          {:ok, conn, response} ->
            response_with_protocol = Map.put(response, :protocol, protocol)

            send_sequential_requests(conn, rest, timeout, protocol, [
              response_with_protocol | responses
            ])

          {:error, reason} ->
            {:error, conn, reason}
        end

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end
end
