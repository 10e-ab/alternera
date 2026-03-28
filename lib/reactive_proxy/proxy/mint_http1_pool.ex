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

  alias ReactiveProxy.Proxy.ConnectionRecorder
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Proxy.TlsInfoExtractor
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.SSL.CertificateVerifier

  defmodule State do
    @moduledoc false
    defstruct [:name, :opts]
  end

  defmodule Connection do
    @moduledoc false
    defstruct [
      :mint,
      :scheme,
      :host,
      :port,
      :last_checkin,
      :max_idle_time,
      :outbound_connection_id,
      request_count: 0,
      bytes_sent: 0,
      bytes_received: 0,
      connection_reuse_count: 0
    ]
  end

  @doc """
  Start a new HTTP/1.1 connection pool.
  """
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      # :temporary — pools are recreated on demand by ensure_http1_pool_exists,
      # so the supervisor should NOT auto-restart them (avoids counting toward max_restarts).
      restart: :temporary
    }
  end

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    # Increased default from 10 to reduce connection establishment overhead
    pool_size = Keyword.get(opts, :pool_size, 50)

    conn_max_idle_time =
      Keyword.get(
        opts,
        :conn_max_idle_time,
        Defaults.http1_idle_timeout_ms()
      )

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
    receive_timeout = Keyword.get(opts, :timeout, 60_000)
    conn_max_idle_time = Keyword.get(opts, :conn_max_idle_time, 10_000)
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    response_callback = Keyword.get(opts, :response_callback)

    Logger.debug(
      "MintHttp1Pool.request starting - pool: #{inspect(pool)}, #{scheme}://#{host}:#{port}#{path}"
    )

    request_context = %{
      scheme: scheme,
      host: host,
      port: port,
      path: path,
      method: method,
      headers: headers,
      body: body,
      receive_timeout: receive_timeout,
      conn_max_idle_time: conn_max_idle_time,
      tenant_id: tenant_id,
      response_callback: response_callback,
      opts: opts
    }

    # Track pool checkout time separately
    checkout_start = System.monotonic_time(:microsecond)

    NimblePool.checkout!(
      pool,
      :checkout,
      fn {pool_pid, _ref}, {_state_type, conn, _idle_time} ->
        checkout_duration = System.monotonic_time(:microsecond) - checkout_start
        caller_pid = self()

        Logger.debug(
          "[Pool Checkout CB] pool_pid=#{inspect(pool_pid)}, caller_pid=#{inspect(caller_pid)}, " <>
            "conn_host=#{conn && conn.host}:#{conn && conn.port}"
        )

        :telemetry.execute(
          [:reactive_proxy, :pool, :checkout],
          %{duration: checkout_duration},
          %{host: host, port: port, tenant_id: tenant_id}
        )

        # Pass both caller_pid and pool_pid so we can transfer ownership correctly
        execute_pooled_request(conn, caller_pid, pool_pid, request_context)
      end,
      pool_timeout
    )
  end

  defp execute_pooled_request(conn, caller_pid, pool_pid, ctx) do
    start_time = System.monotonic_time(:millisecond)

    {conn, connect_error} =
      ensure_connected(
        conn,
        ctx.scheme,
        ctx.host,
        ctx.port,
        ctx.conn_max_idle_time,
        ctx.tenant_id,
        ctx.opts
      )

    if conn == nil do
      handle_connection_failure(ctx.scheme, ctx.host, ctx.port, connect_error)
    else
      conn = transfer_to_caller(conn, caller_pid, ctx)
      execute_and_handle_result(conn, pool_pid, ctx, start_time)
    end
  end

  defp handle_connection_failure(scheme, host, port, connect_error) do
    Logger.error("Failed to establish connection to #{scheme}://#{host}:#{port}")

    error_reason =
      if connect_error, do: {:connection_failed, connect_error}, else: :connection_failed

    {{:error, %Mint.TransportError{reason: error_reason}}, :closed}
  end

  defp transfer_to_caller(conn, pid, ctx) do
    if conn && conn.mint do
      case Mint.HTTP1.controlling_process(conn.mint, pid) do
        {:ok, mint} ->
          %{conn | mint: mint}

        {:error, reason} ->
          Logger.error("Failed to transfer connection: #{inspect(reason)}")
          if conn.mint, do: Mint.HTTP1.close(conn.mint)

          {new_conn, _error} =
            connect(
              ctx.scheme,
              ctx.host,
              ctx.port,
              ctx.conn_max_idle_time,
              ctx.tenant_id,
              ctx.opts
            )

          new_conn
      end
    else
      conn
    end
  end

  defp execute_and_handle_result(conn, pool_pid, ctx, start_time) do
    case make_request(
           conn,
           ctx.path,
           ctx.method,
           ctx.headers,
           ctx.body,
           ctx.receive_timeout,
           ctx.response_callback
         ) do
      {:ok, response, conn} ->
        conn = update_conn_stats(conn, ctx.body, response)
        handle_successful_request(response, conn, pool_pid, ctx.host, ctx.tenant_id, start_time)

      {:error, reason, conn} ->
        handle_failed_request(reason, conn, pool_pid, ctx.tenant_id, start_time)
    end
  end

  defp handle_successful_request(response, conn, pool_pid, host, tenant_id, start_time) do
    duration_ms = System.monotonic_time(:millisecond) - start_time
    Logger.debug("HTTP/1.1 request completed in #{duration_ms}ms")

    :telemetry.execute(
      [:reactive_proxy, :pool, :request],
      # microseconds for consistency
      %{duration: duration_ms * 1000},
      %{host: host, port: conn.port, status: response.status, tenant_id: tenant_id}
    )

    protocol = detect_protocol(conn)
    response = add_protocol_metadata(response, protocol, host, conn.outbound_connection_id)
    conn_after_transfer = transfer_to_pool(conn, pool_pid)

    cond do
      conn_after_transfer == nil ->
        Logger.debug("[Pool] Connection nil after transfer for #{host}:#{conn.port}")
        {{:ok, response}, :closed}

      conn_after_transfer.mint == nil ->
        Logger.debug("[Pool] Connection mint nil after transfer for #{host}:#{conn.port}")
        {{:ok, response}, :closed}

      not Mint.HTTP1.open?(conn_after_transfer.mint) ->
        Logger.debug("[Pool] Connection not open after request for #{host}:#{conn.port}")
        {{:ok, response}, :closed}

      true ->
        {{:ok, response}, {:ok, conn_after_transfer}}
    end
  end

  defp handle_failed_request(reason, conn, pool_pid, tenant_id, start_time) do
    duration = System.monotonic_time(:millisecond) - start_time
    Logger.warning("HTTP/1.1 request failed after #{duration}ms: #{inspect(reason)}")

    # Emit telemetry for failed requests too
    :telemetry.execute(
      [:reactive_proxy, :pool, :request],
      %{duration: duration * 1000},
      %{host: conn.host, port: conn.port, status: 0, error: true, tenant_id: tenant_id}
    )

    conn = transfer_to_pool(conn, pool_pid)

    if conn && conn.mint && Mint.HTTP1.open?(conn.mint) do
      {{:error, reason}, {:ok, conn}}
    else
      {{:error, reason}, :closed}
    end
  end

  defp transfer_to_pool(conn, pool_pid) do
    if conn && conn.mint do
      # Check if connection is still open before transfer attempt
      is_open = Mint.HTTP1.open?(conn.mint)

      Logger.debug(
        "[Pool transfer_to_pool] Transferring #{conn.host}:#{conn.port} to pool " <>
          "#{inspect(pool_pid)}, open?=#{is_open}"
      )

      if is_open do
        # Transfer socket ownership from caller (self()) to pool process
        case Mint.HTTP1.controlling_process(conn.mint, pool_pid) do
          {:ok, mint} ->
            Logger.debug("[Pool transfer_to_pool] Transfer SUCCESS for #{conn.host}:#{conn.port}")
            %{conn | mint: mint}

          {:error, reason} ->
            # IMPORTANT: Close the connection to prevent socket leak!
            Logger.warning(
              "[Pool transfer_to_pool] Transfer FAILED for #{conn.host}:#{conn.port}: #{inspect(reason)}"
            )

            Mint.HTTP1.close(conn.mint)
            nil
        end
      else
        Logger.warning("[Pool transfer_to_pool] Connection already closed before transfer!")
        Mint.HTTP1.close(conn.mint)
        nil
      end
    else
      Logger.debug(
        "[Pool transfer_to_pool] No connection to transfer: conn=#{conn != nil}, mint=#{conn && conn.mint != nil}"
      )

      conn
    end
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
    idle_time = calculate_idle_time(conn)
    do_handle_checkout(conn, pid, idle_time, pool_state)
  end

  defp calculate_idle_time(nil), do: 0
  defp calculate_idle_time(%{last_checkin: nil}), do: 0

  defp calculate_idle_time(%{last_checkin: last_checkin}),
    do: System.monotonic_time() - last_checkin

  defp do_handle_checkout(nil, _pid, idle_time, pool_state) do
    {:ok, {:fresh, nil, idle_time}, nil, pool_state}
  end

  defp do_handle_checkout(%{mint: nil} = conn, _pid, idle_time, pool_state) do
    {:ok, {:fresh, nil, idle_time}, conn, pool_state}
  end

  defp do_handle_checkout(conn, pid, idle_time, pool_state) do
    idle_time_ms = System.convert_time_unit(idle_time, :native, :millisecond)
    max_idle_time_ms = conn.max_idle_time || 10_000

    cond do
      idle_time_ms > max_idle_time_ms ->
        Logger.debug(
          "Connection exceeded max idle time (#{idle_time_ms}ms > #{max_idle_time_ms}ms), removing"
        )

        Mint.HTTP1.close(conn.mint)
        {:remove, :closed, pool_state}

      not Mint.HTTP1.open?(conn.mint) ->
        Logger.debug("Connection is not open, removing")
        {:remove, :closed, pool_state}

      true ->
        validate_and_transfer_connection(conn, pid, idle_time, pool_state)
    end
  end

  defp validate_and_transfer_connection(conn, pid, idle_time, pool_state) do
    case Mint.HTTP1.set_mode(conn.mint, :passive) do
      {:ok, mint} ->
        transfer_connection_to_caller(conn, mint, pid, idle_time, pool_state)

      {:error, reason} ->
        Logger.debug("Connection failed mode validation: #{inspect(reason)}, removing")
        Mint.HTTP1.close(conn.mint)
        {:remove, :closed, pool_state}
    end
  end

  defp transfer_connection_to_caller(conn, mint, pid, idle_time, pool_state) do
    case Mint.HTTP1.controlling_process(mint, pid) do
      {:ok, mint} ->
        conn = %{conn | mint: mint}
        {:ok, {:reuse, conn, idle_time}, conn, pool_state}

      {:error, reason} ->
        Logger.debug("Failed to transfer connection: #{inspect(reason)}, removing")
        Mint.HTTP1.close(mint)
        {:remove, :closed, pool_state}
    end
  end

  @impl NimblePool
  def handle_checkin({:ok, conn}, _from, _old_conn, pool_state) do
    emit_checkin_event(:checkin_attempt, conn)

    if valid_connection?(conn) do
      conn = %{
        conn
        | last_checkin: System.monotonic_time(),
          connection_reuse_count: conn.connection_reuse_count + 1
      }

      set_connection_active_mode(conn, pool_state)
    else
      remove_invalid_connection(conn, :checkin_invalid, pool_state)
    end
  end

  def handle_checkin(:closed, _from, _old_conn, pool_state) do
    Logger.debug("[Pool] Received :closed status on checkin")
    emit_checkin_event(:checkin_closed, nil)
    {:remove, :closed, pool_state}
  end

  defp valid_connection?(conn), do: conn && conn.mint && Mint.HTTP1.open?(conn.mint)

  defp set_connection_active_mode(conn, pool_state) do
    case Mint.HTTP1.set_mode(conn.mint, :active) do
      {:ok, mint} ->
        Logger.debug("[Pool] Connection checked in for #{conn.host}:#{conn.port}")
        emit_checkin_event(:checkin_success, conn)
        {:ok, %{conn | mint: mint}, pool_state}

      {:error, reason} ->
        Logger.warning(
          "[Pool] Checkin set_mode failed for #{conn.host}:#{conn.port}: #{inspect(reason)}"
        )

        emit_checkin_event(:checkin_transfer_failed, conn)
        if conn.mint, do: Mint.HTTP1.close(conn.mint)
        {:remove, :closed, pool_state}
    end
  end

  defp remove_invalid_connection(conn, event, pool_state) do
    Logger.debug(
      "[Pool] Connection invalid on checkin for #{conn && conn.host}:#{conn && conn.port}"
    )

    emit_checkin_event(event, conn)
    if conn && conn.mint, do: Mint.HTTP1.close(conn.mint)
    {:remove, :closed, pool_state}
  end

  defp emit_checkin_event(reason, conn) do
    :telemetry.execute(
      [:reactive_proxy, :pool, :checkin_event],
      %{count: 1},
      %{
        reason: reason,
        host: conn && conn.host,
        port: conn && conn.port
      }
    )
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
  def terminate_worker(reason, conn, pool_state) when conn != nil and conn.mint != nil do
    record_outbound_close(conn, reason)
    Mint.HTTP1.close(conn.mint)
    {:ok, pool_state}
  end

  def terminate_worker(_reason, _conn, pool_state) do
    {:ok, pool_state}
  end

  @impl NimblePool
  def handle_ping(worker_state, _pool_state) do
    # Connection has been idle too long - close it to free the socket
    Logger.debug("HTTP/1.1 connection idle, closing")

    # Emit telemetry for idle timeout
    :telemetry.execute(
      [:reactive_proxy, :pool, :idle_timeout],
      %{count: 1},
      %{
        host: worker_state && worker_state.host,
        port: worker_state && worker_state.port,
        protocol: :http1
      }
    )

    {:remove, :idle_timeout}
  end

  # Private functions

  defp ensure_connected(nil, scheme, host, port, max_idle_time, tenant_id, opts) do
    emit_pool_event(:fresh_worker, host, port, tenant_id)
    connect(scheme, host, port, max_idle_time, tenant_id, opts)
  end

  defp ensure_connected(conn, scheme, host, port, max_idle_time, tenant_id, opts) do
    # Check if connection matches and is open
    cond do
      conn.scheme != scheme ->
        emit_pool_event(:scheme_mismatch, host, port, tenant_id)
        if conn.mint, do: Mint.HTTP1.close(conn.mint)
        connect(scheme, host, port, max_idle_time, tenant_id, opts)

      conn.host != host ->
        emit_pool_event(:host_mismatch, host, port, tenant_id)
        if conn.mint, do: Mint.HTTP1.close(conn.mint)
        connect(scheme, host, port, max_idle_time, tenant_id, opts)

      conn.port != port ->
        emit_pool_event(:port_mismatch, host, port, tenant_id)
        if conn.mint, do: Mint.HTTP1.close(conn.mint)
        connect(scheme, host, port, max_idle_time, tenant_id, opts)

      conn.mint == nil ->
        emit_pool_event(:mint_nil, host, port, tenant_id)
        connect(scheme, host, port, max_idle_time, tenant_id, opts)

      not Mint.HTTP1.open?(conn.mint) ->
        emit_pool_event(:connection_closed, host, port, tenant_id)
        Mint.HTTP1.close(conn.mint)
        connect(scheme, host, port, max_idle_time, tenant_id, opts)

      true ->
        # Connection is valid and can be reused
        emit_pool_event(:reused, host, port, tenant_id)
        {conn, nil}
    end
  end

  defp emit_pool_event(reason, host, port, tenant_id) do
    :telemetry.execute(
      [:reactive_proxy, :pool, :connection_decision],
      %{count: 1},
      %{reason: reason, host: host, port: port, tenant_id: tenant_id}
    )
  end

  defp connect(scheme, host, port, max_idle_time, tenant_id, _opts) do
    Logger.debug("Establishing new HTTP/1.1 connection to #{scheme}://#{host}:#{port}")

    t_opts = transport_opts(scheme, tenant_id, host)

    case t_opts do
      {:error, reason} ->
        Logger.error(
          "HTTP/1.1 pool connection aborted for #{scheme}://#{host}:#{port}: #{inspect(reason)}"
        )

        {nil, reason}

      {:ok, opts} ->
        connect_with_opts(scheme, host, port, max_idle_time, tenant_id, opts)
    end
  end

  defp connect_with_opts(scheme, host, port, max_idle_time, tenant_id, t_opts) do
    conn_opts = [
      mode: :passive,
      transport_opts: t_opts,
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
    start = System.monotonic_time(:microsecond)

    # Use Mint.HTTP1.connect directly for HTTP/1.1
    result = Mint.HTTP1.connect(scheme, host, port, conn_opts)
    duration = System.monotonic_time(:microsecond) - start

    :telemetry.execute(
      [:reactive_proxy, :pool, :connect],
      %{duration: duration},
      %{
        host: host,
        port: port,
        tenant_id: tenant_id,
        scheme: scheme,
        success: match?({:ok, _}, result)
      }
    )

    case result do
      {:ok, mint} ->
        Logger.debug("Connected successfully in #{div(duration, 1000)}ms")

        outbound_id = record_outbound_open(mint, scheme, host, port, tenant_id, duration)

        conn = %Connection{
          mint: mint,
          scheme: scheme,
          host: host,
          port: port,
          last_checkin: System.monotonic_time(),
          max_idle_time: max_idle_time,
          outbound_connection_id: outbound_id
        }

        {conn, nil}

      {:error, reason} ->
        Logger.error("Failed to connect after #{div(duration, 1000)}ms: #{inspect(reason)}")
        # Return nil connection and the error reason
        {nil, reason}
    end
  end

  defp transport_opts(:https, tenant_id, hostname)
       when is_binary(tenant_id) and is_binary(hostname) do
    # Get SSL options from CertificateVerifier
    # Settings are cached in SettingsCache GenServer, shared across all processes
    case CertificateVerifier.get_ssl_options(tenant_id, hostname) do
      {:ok, ssl_opts} ->
        # Merge with TLS and TCP optimizations
        {:ok,
         ssl_opts ++
           [
             # TLS 1.3 preferred - 1-RTT handshake vs 2-RTT for TLS 1.2 (~40% faster)
             versions: [:"tlsv1.3", :"tlsv1.2"],
             # TLS 1.3 session tickets for 0-RTT resumption
             session_tickets: :auto,
             # TLS 1.2 session resumption via session IDs
             reuse_sessions: true,
             # Enable TCP keepalive to prevent server from closing idle connections
             keepalive: true,
             # Disable Nagle's algorithm for lower latency
             nodelay: true,
             # Larger buffers for faster TLS handshakes
             sndbuf: 256 * 1024,
             recbuf: 256 * 1024
           ]}

      {:error, reason} ->
        Logger.error(
          "CertificateVerifier failed for tenant #{tenant_id}, host #{hostname}: #{inspect(reason)}"
        )

        {:error, %Mint.TransportError{reason: {:tls_verification_failed, reason}}}
    end
  end

  defp transport_opts(:https, _tenant_id, _hostname) do
    Logger.error(
      "HTTPS connection without tenant TLS settings — refusing to connect. " <>
        "This is a security boundary violation: tenant_id and hostname must be binaries."
    )

    {:error, %Mint.TransportError{reason: :missing_tenant_context}}
  end

  defp transport_opts(_scheme, _tenant_id, _hostname) do
    {:ok,
     [
       # Enable TCP keepalive for HTTP connections too
       keepalive: true,
       # Disable Nagle's algorithm for lower latency
       nodelay: true,
       # Match client-side buffer sizes for consistency
       sndbuf: 256 * 1024,
       recbuf: 256 * 1024
     ]}
  end

  defp make_request(conn, path, method, headers, body, timeout, response_callback) do
    method = normalize_method(method)

    Logger.debug(
      "Making request: #{method} #{path}, response streaming: #{inspect(response_callback != nil)}"
    )

    do_make_request(conn, path, method, headers, body, timeout, response_callback)
  end

  defp do_make_request(conn, path, method, headers, stream_fn, timeout, response_callback)
       when is_function(stream_fn, 0) do
    Logger.debug("Handling streaming request body")
    make_streaming_request(conn, path, method, headers, stream_fn, timeout, response_callback)
  end

  defp do_make_request(conn, path, method, headers, body, timeout, response_callback) do
    case Mint.HTTP1.request(conn.mint, method, path, headers, body) do
      {:ok, mint, request_ref} ->
        Logger.debug("Request sent, waiting for response...")
        handle_response_reception(conn, mint, request_ref, timeout, response_callback)

      {:error, mint, reason} ->
        Logger.error("Failed to send request: #{inspect(reason)}")
        {:error, reason, %{conn | mint: mint}}
    end
  end

  defp handle_response_reception(conn, mint, request_ref, timeout, nil) do
    case receive_responses(mint, request_ref, timeout, []) do
      {:ok, mint, responses} ->
        Logger.debug("Got #{length(responses)} response parts")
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

  defp handle_response_reception(conn, mint, request_ref, timeout, response_callback) do
    case receive_streaming_responses(mint, request_ref, timeout, response_callback) do
      {:ok, mint, response_summary} ->
        Logger.debug("Streaming response complete")
        {:ok, response_summary, %{conn | mint: mint}}

      {:error, mint, reason} ->
        Logger.warning("Failed to stream responses: #{inspect(reason)}")
        {:error, reason, %{conn | mint: mint}}

      {:error, reason} ->
        Logger.warning("Streaming response error: #{inspect(reason)}")
        {:error, reason, conn}
    end
  end

  # Handle streaming request bodies
  defp make_streaming_request(conn, path, method, headers, stream_fn, timeout, response_callback) do
    Logger.info("Starting streaming request: #{method} #{path}")

    case Mint.HTTP1.request(conn.mint, method, path, headers, :stream) do
      {:ok, mint, request_ref} ->
        handle_streaming_body(conn, mint, request_ref, stream_fn, timeout, response_callback)

      {:error, mint, reason} ->
        Logger.error("Failed to start streaming request: #{inspect(reason)}")
        {:error, reason, %{conn | mint: mint}}
    end
  end

  defp handle_streaming_body(conn, mint, request_ref, stream_fn, timeout, response_callback) do
    case stream_body_chunks(mint, request_ref, stream_fn) do
      {:ok, mint} ->
        Logger.debug("Body streaming complete, waiting for response...")
        handle_response_reception(conn, mint, request_ref, timeout, response_callback)

      {:error, mint, reason} ->
        Logger.error("Failed to stream body: #{inspect(reason)}")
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

      {:eof, trailers} ->
        # End of stream with trailing headers
        Mint.HTTP1.stream_request_body(mint, request_ref, {:eof, trailers})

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

    initial_state = %{
      status: nil,
      headers: [],
      bytes_received: 0,
      trailers: [],
      body_started: false
    }

    receive_streaming_loop(mint, ref, deadline, callback, initial_state)
  end

  defp receive_streaming_loop(mint, ref, deadline, callback, state) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    if remaining == 0 do
      Logger.warning("Response streaming timeout")
      {:error, mint, :timeout}
    else
      do_receive_streaming(mint, ref, deadline, callback, state, remaining)
    end
  end

  defp do_receive_streaming(mint, ref, deadline, callback, state, remaining) do
    case Mint.HTTP1.recv(mint, 0, remaining) do
      {:ok, mint, responses} ->
        ref_responses = filter_responses_for_ref(responses, ref)
        {new_state, continue?} = process_streaming_responses(ref_responses, state, callback)
        handle_streaming_continuation(mint, ref, deadline, callback, new_state, continue?)

      {:error, mint, %Mint.TransportError{reason: :timeout}, _responses} ->
        Logger.warning("Response streaming transport timeout")
        {:error, mint, %Mint.TransportError{reason: :timeout}}

      {:error, mint, reason, _responses} ->
        Logger.warning("Response streaming error: #{inspect(reason)}")
        {:error, mint, reason}
    end
  end

  defp filter_responses_for_ref(responses, ref) do
    Enum.filter(responses, fn
      {_type, ^ref, _data} -> true
      {_type, ^ref} -> true
      _ -> false
    end)
  end

  defp process_streaming_responses(responses, state, callback) do
    Enum.reduce(responses, {state, true}, fn response, {acc, cont} ->
      process_single_streaming_response(response, acc, cont, callback)
    end)
  end

  defp process_single_streaming_response({:status, _ref, status}, acc, cont, callback)
       when status >= 101 do
    callback.({:status, status})
    {%{acc | status: status}, cont}
  end

  # Skip 1xx informational statuses (100 Continue) - they precede the real response
  defp process_single_streaming_response({:status, _ref, _status}, acc, cont, _callback),
    do: {acc, cont}

  defp process_single_streaming_response({:headers, _ref, headers}, acc, cont, callback) do
    if acc.body_started do
      # Second headers event after data — these are trailers
      callback.({:trailers, headers})
      {%{acc | trailers: acc.trailers ++ headers}, cont}
    else
      callback.({:headers, headers})
      {%{acc | headers: acc.headers ++ headers}, cont}
    end
  end

  defp process_single_streaming_response({:data, _ref, data}, acc, cont, callback) do
    callback.({:data, data})
    {%{acc | bytes_received: acc.bytes_received + byte_size(data), body_started: true}, cont}
  end

  defp process_single_streaming_response({:done, _ref}, acc, _cont, _callback), do: {acc, false}
  defp process_single_streaming_response(_, acc, cont, _callback), do: {acc, cont}

  defp handle_streaming_continuation(mint, ref, deadline, callback, state, true) do
    receive_streaming_loop(mint, ref, deadline, callback, state)
  end

  defp handle_streaming_continuation(mint, _ref, _deadline, _callback, state, false) do
    Logger.debug("Streaming response complete, #{state.bytes_received} bytes received")

    response_summary = %{
      status: state.status,
      headers: state.headers,
      body: "",
      bytes_received: state.bytes_received,
      trailers: state.trailers
    }

    {:ok, mint, response_summary}
  end

  defp process_responses(responses) do
    # Use iodata list for O(n) performance instead of O(n²) binary concatenation
    result =
      Enum.reduce(
        responses,
        %{status: nil, headers: [], body: [], trailers: [], body_started: false},
        fn
          {:status, _ref, status}, acc when status >= 101 ->
            # Record final status codes (101+), skip 100 Continue
            %{acc | status: status}

          {:status, _ref, _status}, acc ->
            # Skip 100 Continue
            acc

          {:headers, _ref, headers}, acc ->
            if acc.body_started do
              # Second headers event after data — these are trailers
              %{acc | trailers: acc.trailers ++ headers}
            else
              %{acc | headers: acc.headers ++ headers}
            end

          {:data, _ref, data}, acc ->
            # Accumulate as iodata list for O(n) performance
            %{acc | body: [acc.body, data], body_started: true}

          {:done, _ref}, acc ->
            acc

          _, acc ->
            acc
        end
      )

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

  defp add_protocol_metadata(response, protocol, host, outbound_connection_id) do
    headers_map =
      response.headers
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        key_lower = String.downcase(key)
        Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
      end)

    result = %Response{
      status: response.status,
      headers: headers_map,
      body: response.body,
      trailers: Map.get(response, :trailers, []),
      private: %{
        protocol_version: protocol,
        mint_detected: true,
        connection_type: :pooled,
        host: host,
        http2_multiplexed: false,
        outbound_connection_id: outbound_connection_id
      }
    }

    # Preserve bytes_received from streaming callback responses (body is "" but
    # bytes_received tracks the actual size). Without this, inbound connection
    # stats cannot determine the response size for streamed responses.
    if Map.has_key?(response, :bytes_received) do
      Map.put(result, :bytes_received, response.bytes_received)
    else
      result
    end
  end

  # --- Connection stats tracking ---

  defp update_conn_stats(conn, body, response) do
    request_body_size = body_size(body)
    response_body_size = response_body_size(response)

    %{
      conn
      | request_count: conn.request_count + 1,
        bytes_sent: conn.bytes_sent + request_body_size,
        bytes_received: conn.bytes_received + response_body_size
    }
  end

  defp body_size(body) when is_binary(body), do: byte_size(body)
  defp body_size(nil), do: 0
  # Streaming body function - size not available
  defp body_size(_), do: 0

  defp response_body_size(%{body: body}) when is_binary(body), do: byte_size(body)
  defp response_body_size(%{bytes_received: n}) when is_integer(n), do: n
  defp response_body_size(_), do: 0

  # --- Outbound connection recording ---

  defp record_outbound_open(mint, scheme, host, port, tenant_id, handshake_duration_us) do
    # Extract TLS info for HTTPS connections
    {tls_info, cert_info} =
      if scheme == :https do
        socket = Mint.HTTP.get_socket(mint)
        tls = TlsInfoExtractor.extract_tls_info(socket)
        alpn = TlsInfoExtractor.extract_alpn_protocol(socket)
        cert = TlsInfoExtractor.extract_server_cert_info(socket)
        {Map.put(tls, :alpn_protocol, alpn), cert}
      else
        {%{}, %{}}
      end

    ConnectionRecorder.record_outbound_open(
      Map.merge(tls_info, cert_info)
      |> Map.merge(%{
        pool_type: :http1,
        host: host,
        port: port,
        connection_type: scheme,
        tenant_id: tenant_id,
        handshake_duration_us: handshake_duration_us
      })
    )
  end

  defp record_outbound_close(%Connection{outbound_connection_id: nil}, _reason), do: :ok

  defp record_outbound_close(%Connection{outbound_connection_id: id} = conn, reason) do
    ConnectionRecorder.record_outbound_close(id, reason, %{
      request_count: conn.request_count,
      bytes_sent: conn.bytes_sent,
      bytes_received: conn.bytes_received,
      connection_reuse_count: conn.connection_reuse_count
    })
  end
end
