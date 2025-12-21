defmodule ReactiveProxy.Proxy.MintHttp1Pool do
  @moduledoc """
  HTTP/1.1 connection pool using NimblePool and Mint.

  Provides connection pooling for HTTP/1.1 connections with:
  - Lazy connection establishment
  - Connection reuse
  - Automatic connection cleanup
  - Protocol detection for HTTP/1.1 connections
  """

  @behaviour NimblePool

  require Logger

  alias ReactiveProxy.SSL.CertificateVerifier

  defmodule State do
    @moduledoc false
    defstruct [:name, :opts]
  end

  defmodule Connection do
    @moduledoc false
    defstruct [:mint, :scheme, :host, :port, :last_checkin, :max_idle_time]
  end

  @doc """
  Start a new HTTP/1.1 connection pool.
  """
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    pool_size = Keyword.get(opts, :pool_size, 10)
    conn_max_idle_time = Keyword.get(opts, :conn_max_idle_time, 10_000)

    NimblePool.start_link(
      worker: {__MODULE__, opts},
      pool_size: pool_size,
      lazy: true,
      worker_idle_timeout: conn_max_idle_time,
      name: name
    )
  end

  @doc """
  Make an HTTP request using the pool.

  Options:
    * `:response_callback` - Optional function called for each response chunk.
      Function receives `{:headers, headers}` or `{:data, chunk}` and must return `:ok`.
      When provided, response body will not be buffered.
  """
  def request(pool, scheme, host, port, path, method, headers, body, opts) do
    pool_timeout = Keyword.get(opts, :pool_timeout, 5_000)
    receive_timeout = Keyword.get(opts, :timeout, 30_000)
    conn_max_idle_time = Keyword.get(opts, :conn_max_idle_time, 10_000)
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    response_callback = Keyword.get(opts, :response_callback)

    Logger.debug(
      "MintHttp1Pool.request starting - pool: #{inspect(pool)}, #{scheme}://#{host}:#{port}#{path}, streaming: #{inspect(response_callback != nil)}"
    )

    NimblePool.checkout!(
      pool,
      :checkout,
      fn {pid, _ref}, {state_type, conn, idle_time} ->
        Logger.debug(
          "Checked out connection - state: #{state_type}, idle: #{idle_time}ms, caller: #{inspect(pid)}"
        )

        start_time = System.monotonic_time(:millisecond)

        # Connect if needed
        {conn, connect_error} =
          ensure_connected(conn, scheme, host, port, conn_max_idle_time, tenant_id, opts)

        Logger.debug("Connection ready: #{inspect(conn != nil)}")

        # Check if connection failed
        if conn == nil do
          # Connection failed (e.g., SSL verification error)
          Logger.error("Failed to establish connection to #{scheme}://#{host}:#{port}")

          error_reason =
            if connect_error, do: {:connection_failed, connect_error}, else: :connection_failed

          {{:error, %Mint.TransportError{reason: error_reason}}, :closed}
        else
          # Ensure the connection is owned by the calling process
          conn =
            if conn && conn.mint do
              case Mint.HTTP1.controlling_process(conn.mint, pid) do
                {:ok, mint} ->
                  Logger.debug("Transferred connection to caller process #{inspect(pid)}")
                  %{conn | mint: mint}

                {:error, reason} ->
                  Logger.error("Failed to transfer connection: #{inspect(reason)}")
                  # Connection is dead, reconnect
                  if conn.mint, do: Mint.HTTP1.close(conn.mint)

                  {new_conn, _error} =
                    connect(scheme, host, port, conn_max_idle_time, tenant_id, opts)

                  new_conn
              end
            else
              conn
            end

          # Make the request
          case make_request(conn, path, method, headers, body, receive_timeout, response_callback) do
            {:ok, response, conn} ->
              duration = System.monotonic_time(:millisecond) - start_time
              Logger.debug("HTTP/1.1 request completed in #{duration}ms")

              # Add protocol information to response
              protocol = detect_protocol(conn)
              response = add_protocol_metadata(response, protocol, host)

              # Transfer connection back to pool process
              parent = self()

              conn =
                case Mint.HTTP1.controlling_process(conn.mint, parent) do
                  {:ok, mint} ->
                    %{conn | mint: mint}

                  {:error, _} ->
                    # Connection is dead
                    nil
                end

              # Return response and connection state
              if conn && Mint.HTTP1.open?(conn.mint) do
                {{:ok, response}, {:ok, conn}}
              else
                {{:ok, response}, :closed}
              end

            {:error, reason, conn} ->
              duration = System.monotonic_time(:millisecond) - start_time
              Logger.warning("HTTP/1.1 request failed after #{duration}ms: #{inspect(reason)}")

              # Transfer connection back if it's still alive
              conn =
                if conn && conn.mint do
                  parent = self()

                  case Mint.HTTP1.controlling_process(conn.mint, parent) do
                    {:ok, mint} ->
                      %{conn | mint: mint}

                    {:error, _} ->
                      nil
                  end
                else
                  conn
                end

              if conn && conn.mint && Mint.HTTP1.open?(conn.mint) do
                {{:error, reason}, {:ok, conn}}
              else
                {{:error, reason}, :closed}
              end
          end
        end
      end,
      pool_timeout
    )
  end

  # NimblePool callbacks

  @impl NimblePool
  def init_pool(opts) do
    # Initialize the pool state with max idle time
    state = %State{
      name: Keyword.get(opts, :name),
      opts: Keyword.put_new(opts, :conn_max_idle_time, 10_000)
    }

    {:ok, state}
  end

  @impl NimblePool
  def init_worker(%State{} = pool_state) do
    # pool_state is the State struct from init_pool
    # Start with no connection (lazy initialization)
    {:ok, nil, pool_state}
  end

  @impl NimblePool
  def handle_checkout(:checkout, {pid, _} = _from, conn, pool_state) do
    # Calculate idle time for monitoring
    idle_time =
      if conn && conn.last_checkin, do: System.monotonic_time() - conn.last_checkin, else: 0

    # Check if connection is still fresh (no mint connection yet)
    if conn == nil || conn.mint == nil do
      # Fresh connection, no validation needed
      {:ok, {:fresh, nil, idle_time}, conn, pool_state}
    else
      # Validate connection is still usable before reusing
      idle_time_ms = System.convert_time_unit(idle_time, :native, :millisecond)
      max_idle_time_ms = conn.max_idle_time || 10_000

      cond do
        # Connection exceeded max idle time
        idle_time_ms > max_idle_time_ms ->
          Logger.debug(
            "Connection exceeded max idle time (#{idle_time_ms}ms > #{max_idle_time_ms}ms), removing"
          )

          Mint.HTTP1.close(conn.mint)
          {:remove, :closed, pool_state}

        # Connection is not open
        not Mint.HTTP1.open?(conn.mint) ->
          Logger.debug("Connection is not open, removing")
          {:remove, :closed, pool_state}

        # Try to validate by setting mode and transferring
        true ->
          # Try to set to passive mode to validate connection
          case Mint.HTTP1.set_mode(conn.mint, :passive) do
            {:ok, mint} ->
              # Connection is valid, try to transfer to caller
              case Mint.HTTP1.controlling_process(mint, pid) do
                {:ok, mint} ->
                  conn = %{conn | mint: mint}
                  {:ok, {:reuse, conn, idle_time}, conn, pool_state}

                {:error, reason} ->
                  Logger.debug("Failed to transfer connection: #{inspect(reason)}, removing")
                  Mint.HTTP1.close(mint)
                  {:remove, :closed, pool_state}
              end

            {:error, reason} ->
              Logger.debug("Connection failed mode validation: #{inspect(reason)}, removing")

              Mint.HTTP1.close(conn.mint)
              {:remove, :closed, pool_state}
          end
      end
    end
  end

  @impl NimblePool
  def handle_checkin({:ok, conn}, _from, _old_conn, pool_state) do
    # Validate connection before returning to pool
    if conn && conn.mint && Mint.HTTP1.open?(conn.mint) do
      # Update last checkin time
      conn = %{conn | last_checkin: System.monotonic_time()}

      # Transfer back to pool process and set to active mode
      parent = self()

      with {:ok, mint} <- Mint.HTTP1.controlling_process(conn.mint, parent),
           {:ok, mint} <- Mint.HTTP1.set_mode(mint, :active) do
        {:ok, %{conn | mint: mint}, pool_state}
      else
        {:error, reason} ->
          Logger.debug("Failed to checkin connection: #{inspect(reason)}, removing")
          if conn.mint, do: Mint.HTTP1.close(conn.mint)
          {:remove, :closed, pool_state}
      end
    else
      # Connection is not valid, remove it
      Logger.debug("Connection not valid on checkin, removing")
      if conn && conn.mint, do: Mint.HTTP1.close(conn.mint)
      {:remove, :closed, pool_state}
    end
  end

  def handle_checkin(:closed, _from, _old_conn, pool_state) do
    {:remove, :closed, pool_state}
  end

  @impl NimblePool
  def handle_info(message, conn) do
    # Connections are in :active mode while idle in pool
    # We need to handle TCP close messages from the server
    case Mint.HTTP1.stream(conn.mint, message) do
      {:ok, _mint, responses} ->
        # Check if connection closed or errored
        if Enum.any?(responses, &match?({:done, _}, &1)) or
             Enum.any?(responses, &match?({:error, _, _}, &1)) do
          Logger.debug("Connection closed by server while idle, removing from pool")
          {:remove, :closed}
        else
          {:ok, conn}
        end

      {:error, _mint, _reason, _responses} ->
        Logger.debug("Connection error while idle, removing from pool")
        {:remove, :closed}

      :unknown ->
        # Not a Mint message, ignore
        {:ok, conn}
    end
  end

  @impl NimblePool
  def terminate_worker(_reason, conn, pool_state) when conn != nil and conn.mint != nil do
    Mint.HTTP1.close(conn.mint)
    {:ok, pool_state}
  end

  def terminate_worker(_reason, _conn, pool_state) do
    {:ok, pool_state}
  end

  @impl NimblePool
  def handle_ping(_conn, _pool_state) do
    # Pool has been idle too long, stop it
    {:stop, :idle_timeout}
  end

  # Private functions

  defp ensure_connected(nil, scheme, host, port, max_idle_time, tenant_id, opts) do
    connect(scheme, host, port, max_idle_time, tenant_id, opts)
  end

  defp ensure_connected(conn, scheme, host, port, max_idle_time, tenant_id, opts) do
    # Check if connection matches and is open
    if conn.scheme == scheme and conn.host == host and conn.port == port and
         conn.mint != nil and Mint.HTTP1.open?(conn.mint) do
      {conn, nil}
    else
      # Need a new connection
      if conn.mint, do: Mint.HTTP1.close(conn.mint)
      connect(scheme, host, port, max_idle_time, tenant_id, opts)
    end
  end

  defp connect(scheme, host, port, max_idle_time, tenant_id, _opts) do
    Logger.debug("Establishing new HTTP/1.1 connection to #{scheme}://#{host}:#{port}")

    conn_opts = [
      mode: :passive,
      transport_opts: transport_opts(scheme, tenant_id, host),
      # Add connection timeout to prevent hanging on unreachable hosts
      timeout: 30_000,
      # Skip target validation to allow non-RFC-3986-compliant URIs from clients
      # This is essential for proxy behavior - we must pass through whatever the client sends
      skip_target_validation: true,
      # Preserve header case for transparent proxy behavior
      # Some servers/APIs may expect specific header casing (e.g., Authorization vs authorization)
      case_sensitive_headers: true
    ]

    Logger.debug("Connection options: #{inspect(conn_opts)}")
    start = System.monotonic_time(:millisecond)

    # Use Mint.HTTP1.connect directly for HTTP/1.1
    result = Mint.HTTP1.connect(scheme, host, port, conn_opts)
    duration = System.monotonic_time(:millisecond) - start

    case result do
      {:ok, mint} ->
        Logger.debug("Connected successfully in #{duration}ms")

        conn = %Connection{
          mint: mint,
          scheme: scheme,
          host: host,
          port: port,
          last_checkin: System.monotonic_time(),
          max_idle_time: max_idle_time
        }

        {conn, nil}

      {:error, reason} ->
        Logger.error("Failed to connect after #{duration}ms: #{inspect(reason)}")
        # Return nil connection and the error reason
        {nil, reason}
    end
  end

  defp transport_opts(:https, tenant_id, hostname)
       when is_binary(tenant_id) and is_binary(hostname) do
    # Get SSL options from CertificateVerifier
    # Settings are cached in SettingsCache GenServer, shared across all processes
    ssl_opts =
      case CertificateVerifier.get_ssl_options(tenant_id, hostname) do
        {:ok, opts} ->
          opts

        {:error, reason} ->
          Logger.warning(
            "Failed to get SSL options for tenant #{tenant_id}, host #{hostname}: #{inspect(reason)}. Using verify_none."
          )

          [verify: :verify_none]
      end

    # Merge with TCP options
    ssl_opts ++
      [
        # Enable TCP keepalive to prevent server from closing idle connections
        keepalive: true,
        # Disable Nagle's algorithm for lower latency
        nodelay: true,
        # Match client-side buffer sizes for consistency
        sndbuf: 256 * 1024,
        recbuf: 256 * 1024
      ]
  end

  defp transport_opts(:https, _tenant_id, _hostname) do
    # Fallback when tenant_id or hostname not available
    [
      verify: :verify_none,
      keepalive: true,
      nodelay: true,
      sndbuf: 256 * 1024,
      recbuf: 256 * 1024
    ]
  end

  defp transport_opts(_scheme, _tenant_id, _hostname) do
    [
      # Enable TCP keepalive for HTTP connections too
      keepalive: true,
      # Disable Nagle's algorithm for lower latency
      nodelay: true,
      # Match client-side buffer sizes for consistency
      sndbuf: 256 * 1024,
      recbuf: 256 * 1024
    ]
  end

  defp make_request(conn, path, method, headers, body, timeout, response_callback) do
    mint = conn.mint
    method = normalize_method(method)

    Logger.debug(
      "Making request: #{method} #{path}, response streaming: #{inspect(response_callback != nil)}"
    )

    # Check if body is a function (streaming) or regular body
    case body do
      stream_fn when is_function(stream_fn, 0) ->
        Logger.debug("Handling streaming request body")
        make_streaming_request(conn, path, method, headers, stream_fn, timeout, response_callback)

      regular_body ->
        # Stay in passive mode and use recv
        case Mint.HTTP1.request(mint, method, path, headers, regular_body) do
          {:ok, mint, request_ref} ->
            Logger.debug("Request sent, waiting for response...")

            # If we have a response callback, stream the response
            # Otherwise buffer it
            if response_callback do
              case receive_streaming_responses(mint, request_ref, timeout, response_callback) do
                {:ok, mint, response_summary} ->
                  Logger.debug("Streaming response complete")
                  {:ok, response_summary, %{conn | mint: mint}}

                {:error, mint, reason} ->
                  Logger.error("Failed to stream responses: #{inspect(reason)}")
                  {:error, reason, %{conn | mint: mint}}

                {:error, reason} ->
                  Logger.error("Streaming response error: #{inspect(reason)}")
                  {:error, reason, conn}
              end
            else
              case receive_responses(mint, request_ref, timeout, []) do
                {:ok, mint, responses} ->
                  Logger.debug("Got #{length(responses)} response parts")
                  # Process responses into a single response structure
                  response = process_responses(responses)
                  {:ok, response, %{conn | mint: mint}}

                {:error, mint, reason} ->
                  Logger.error("Failed to receive responses: #{inspect(reason)}")
                  {:error, reason, %{conn | mint: mint}}

                {:error, reason} ->
                  Logger.error("Response error: #{inspect(reason)}")
                  {:error, reason, conn}
              end
            end

          {:error, mint, reason} ->
            Logger.error("Failed to send request: #{inspect(reason)}")
            {:error, reason, %{conn | mint: mint}}
        end
    end
  end

  # Handle streaming request bodies
  defp make_streaming_request(
         conn,
         path,
         method,
         headers,
         stream_fn,
         timeout,
         response_callback
       ) do
    mint = conn.mint

    Logger.info("Starting streaming request: #{method} #{path}")

    # Start request with :stream as body
    case Mint.HTTP1.request(mint, method, path, headers, :stream) do
      {:ok, mint, request_ref} ->
        # Stream the body chunks
        case stream_body_chunks(mint, request_ref, stream_fn) do
          {:ok, mint} ->
            Logger.debug("Body streaming complete, waiting for response...")

            # Now receive the response (streaming or buffered)
            if response_callback do
              case receive_streaming_responses(mint, request_ref, timeout, response_callback) do
                {:ok, mint, response_summary} ->
                  Logger.debug("Streaming response complete")
                  {:ok, response_summary, %{conn | mint: mint}}

                {:error, mint, reason} ->
                  Logger.error("Failed to stream responses after request: #{inspect(reason)}")
                  {:error, reason, %{conn | mint: mint}}

                {:error, reason} ->
                  Logger.error("Streaming response error after request: #{inspect(reason)}")
                  {:error, reason, conn}
              end
            else
              case receive_responses(mint, request_ref, timeout, []) do
                {:ok, mint, responses} ->
                  Logger.debug("Got #{length(responses)} response parts")
                  response = process_responses(responses)
                  {:ok, response, %{conn | mint: mint}}

                {:error, mint, reason} ->
                  Logger.error("Failed to receive responses after streaming: #{inspect(reason)}")
                  {:error, reason, %{conn | mint: mint}}

                {:error, reason} ->
                  Logger.error("Response error after streaming: #{inspect(reason)}")
                  {:error, reason, conn}
              end
            end

          {:error, mint, reason} ->
            Logger.error("Failed to stream body: #{inspect(reason)}")
            {:error, reason, %{conn | mint: mint}}
        end

      {:error, mint, reason} ->
        Logger.error("Failed to start streaming request: #{inspect(reason)}")
        {:error, reason, %{conn | mint: mint}}
    end
  end

  # Stream body chunks from the generator function
  defp stream_body_chunks(mint, request_ref, stream_fn) do
    case stream_fn.() do
      {:ok, chunk, next_fn} when is_binary(chunk) ->
        # Send this chunk
        case Mint.HTTP1.stream_request_body(mint, request_ref, chunk) do
          {:ok, mint} ->
            # Continue with next chunk
            stream_body_chunks(mint, request_ref, next_fn)

          {:error, mint, reason} ->
            Logger.error("Mint.HTTP1.stream_request_body failed: #{inspect(reason)}")
            {:error, mint, reason}
        end

      :eof ->
        # End of stream
        Mint.HTTP1.stream_request_body(mint, request_ref, :eof)

      {:error, reason} ->
        Logger.error("Stream function returned error: #{inspect(reason)}")
        {:error, mint, reason}
    end
  end

  defp receive_responses(mint, ref, timeout, acc) do
    deadline = System.monotonic_time(:millisecond) + timeout
    receive_loop(mint, ref, deadline, acc)
  end

  defp receive_loop(mint, ref, deadline, acc) do
    now = System.monotonic_time(:millisecond)
    remaining = max(0, deadline - now)

    if remaining == 0 && acc != [] && done?(acc) do
      # Timeout but we got all the data
      {:ok, mint, acc}
    else
      case Mint.HTTP1.recv(mint, 0, remaining) do
        {:ok, mint, responses} ->
          # Filter responses for our request ref
          ref_responses =
            Enum.filter(responses, fn
              {_type, ^ref, _data} -> true
              {_type, ^ref} -> true
              _ -> false
            end)

          new_acc = acc ++ ref_responses

          # Check if we're done
          if done?(ref_responses) do
            Logger.debug("Received complete response")
            {:ok, mint, new_acc}
          else
            # Continue receiving
            receive_loop(mint, ref, deadline, new_acc)
          end

        {:error, mint, %Mint.TransportError{reason: :timeout}, _responses} ->
          # Check if we actually got all the data we need
          if acc != [] && done?(acc) do
            Logger.debug("Got all data despite timeout")
            {:ok, mint, acc}
          else
            Logger.error("Request timeout")
            {:error, mint, %Mint.TransportError{reason: :timeout}}
          end

        {:error, mint, reason, _responses} ->
          Logger.error("Receive error: #{inspect(reason)}")
          {:error, mint, reason}
      end
    end
  end

  defp done?(responses) do
    Enum.any?(responses, fn
      {:done, _ref} -> true
      _ -> false
    end)
  end

  # Receive responses with streaming callback
  # Calls callback for each chunk instead of buffering
  defp receive_streaming_responses(mint, ref, timeout, callback) do
    deadline = System.monotonic_time(:millisecond) + timeout
    initial_state = %{status: nil, headers: [], bytes_received: 0}
    receive_streaming_loop(mint, ref, deadline, callback, initial_state)
  end

  defp receive_streaming_loop(mint, ref, deadline, callback, state) do
    now = System.monotonic_time(:millisecond)
    remaining = max(0, deadline - now)

    if remaining == 0 do
      Logger.warning("Response streaming timeout")
      {:error, mint, :timeout}
    else
      case Mint.HTTP1.recv(mint, 0, remaining) do
        {:ok, mint, responses} ->
          # Filter responses for our request ref
          ref_responses =
            Enum.filter(responses, fn
              {_type, ^ref, _data} -> true
              {_type, ^ref} -> true
              _ -> false
            end)

          # Process each response part
          {new_state, continue?} =
            Enum.reduce(ref_responses, {state, true}, fn response, {acc, cont} ->
              case response do
                {:status, _ref, status} when status >= 200 ->
                  # Store final status (skip 1xx informational)
                  {%{acc | status: status}, cont}

                {:status, _ref, _status} ->
                  # Ignore 1xx informational status codes
                  {acc, cont}

                {:headers, _ref, headers} ->
                  # Store headers and notify callback
                  new_state = %{acc | headers: acc.headers ++ headers}
                  callback.({:headers, headers})
                  {new_state, cont}

                {:data, _ref, data} ->
                  # Stream data chunk via callback
                  callback.({:data, data})
                  {%{acc | bytes_received: acc.bytes_received + byte_size(data)}, cont}

                {:done, _ref} ->
                  # Response complete
                  {acc, false}

                _ ->
                  {acc, cont}
              end
            end)

          if continue? do
            # Continue receiving
            receive_streaming_loop(mint, ref, deadline, callback, new_state)
          else
            # Done - return summary without body
            Logger.debug(
              "Streaming response complete, #{new_state.bytes_received} bytes received"
            )

            response_summary = %{
              status: new_state.status,
              headers: new_state.headers,
              # No body - streamed via callback
              body: "",
              bytes_received: new_state.bytes_received
            }

            {:ok, mint, response_summary}
          end

        {:error, mint, %Mint.TransportError{reason: :timeout}, _responses} ->
          Logger.error("Response streaming transport timeout")
          {:error, mint, %Mint.TransportError{reason: :timeout}}

        {:error, mint, reason, _responses} ->
          Logger.error("Response streaming error: #{inspect(reason)}")
          {:error, mint, reason}
      end
    end
  end

  defp process_responses(responses) do
    # Use iodata list for O(n) performance instead of O(n²) binary concatenation
    result =
      Enum.reduce(responses, %{status: nil, headers: [], body: []}, fn
        {:status, _ref, status}, acc when status >= 200 ->
          # Only record final status codes (2xx, 3xx, 4xx, 5xx)
          # Skip informational status codes like 100 Continue
          %{acc | status: status}

        {:status, _ref, _status}, acc ->
          # Ignore 1xx informational status codes
          acc

        {:headers, _ref, headers}, acc ->
          %{acc | headers: acc.headers ++ headers}

        {:data, _ref, data}, acc ->
          # Accumulate as iodata list for O(n) performance
          %{acc | body: [acc.body, data]}

        {:done, _ref}, acc ->
          acc

        _, acc ->
          acc
      end)

    # Convert iodata to binary at the end (single operation)
    %{result | body: IO.iodata_to_binary(result.body)}
  end

  defp normalize_method(method) when is_binary(method), do: String.upcase(method)

  defp normalize_method(method) when is_atom(method),
    do: method |> Atom.to_string() |> String.upcase()

  defp detect_protocol(_conn) do
    # Since we're using Mint.HTTP1.connect, it's always HTTP/1.1
    "HTTP/1.1"
  end

  defp add_protocol_metadata(response, protocol, host) do
    headers_map =
      response.headers
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        key_lower = String.downcase(key)
        Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
      end)

    %Req.Response{
      status: response.status,
      headers: headers_map,
      body: response.body,
      private: %{
        protocol_version: protocol,
        mint_detected: true,
        connection_type: :pooled,
        host: host,
        http2_multiplexed: false
      }
    }
  end
end
