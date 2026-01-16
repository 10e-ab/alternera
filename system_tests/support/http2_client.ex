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

  @proxy_host "127.0.0.1"
  @proxy_port 8888
  @default_timeout 10_000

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
    - `:client_ip` - Source IP for proxy auth (default: {127, 0, 0, 3})

  ## Returns
    - `{:ok, %{status: integer, headers: list, body: binary, protocol: atom}}`
    - `{:error, reason}`
  """
  def request_through_proxy(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    path = Keyword.get(opts, :path, "/")
    method = Keyword.get(opts, :method, "GET")
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body, nil)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    client_ip = Keyword.get(opts, :client_ip, {127, 0, 0, 3})

    # Connect through proxy using CONNECT tunnel
    proxy = {:http, @proxy_host, @proxy_port, [transport_opts: [ip: client_ip]]}

    connect_opts = [
      proxy: proxy,
      # Allow both HTTP/2 and HTTP/1.1, preferring HTTP/2
      protocols: [:http2, :http1],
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
    - `:client_ip` - Source IP for proxy auth (default: {127, 0, 0, 3})

  ## Returns
    - `{:ok, [%{status: integer, headers: list, body: binary, stream_id: integer}, ...]}`
    - `{:error, reason}`
  """
  def multiplexed_requests(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    requests = Keyword.fetch!(opts, :requests)
    timeout = Keyword.get(opts, :timeout, 30_000)
    client_ip = Keyword.get(opts, :client_ip, {127, 0, 0, 3})

    proxy = {:http, @proxy_host, @proxy_port, [transport_opts: [ip: client_ip]]}

    connect_opts = [
      proxy: proxy,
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

  # Make a single request on a connection
  defp make_request(conn, method, path, headers, body, timeout) do
    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        collect_response(conn, ref, timeout)

      {:error, _conn, reason} ->
        {:error, reason}
    end
  end

  # Collect response for a single request
  defp collect_response(conn, ref, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_collect_response(conn, ref, deadline, %{status: nil, headers: [], body: []})
  end

  defp do_collect_response(conn, ref, deadline, response) do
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
                {:ok, finalize_response(response)}
              else
                do_collect_response(conn, ref, deadline, response)
              end

            {:error, _conn, reason, _responses} ->
              {:error, reason}

            :unknown ->
              do_collect_response(conn, ref, deadline, response)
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
end
