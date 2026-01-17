defmodule ReactiveProxy.Proxy.MintHttp2Pool do
  @moduledoc """
  HTTP/2 connection pool using gen_statem and Mint.

  Provides connection multiplexing for HTTP/2 with:
  - Stream multiplexing on a single connection
  - Automatic reconnection on failure
  - Protocol detection using Mint.HTTP.protocol/1
  - Fallback to HTTP/1.1 when HTTP/2 is not supported
  """

  @behaviour :gen_statem

  require Logger

  alias ReactiveProxy.SSL.CertificateVerifier

  defstruct [
    :name,
    :conn,
    :scheme,
    :host,
    :port,
    :requests,
    :connecting_from,
    :buffer,
    :protocol,
    :last_used_at,
    :max_concurrent_streams_fallback,
    # Cached max_streams from server settings (for ETS capacity tracking)
    :max_streams,
    # Idle timeout for connections with no active requests
    :idle_timeout_ms,
    # Registry key for cleanup on termination (optional, for pools managed by MintPoolHttpClient)
    :registry_key
  ]

  # ETS table for capacity caching (shared with MintPoolHttpClient)
  @capacity_ets :mint_tenant_pool_registry

  # Default idle timeout for connections with no active requests (2 minutes)
  # Read from config, with fallback to this value
  @default_idle_timeout_ms 120_000

  # Get default idle timeout from config with fallback
  defp default_idle_timeout_ms do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :outbound_http2_idle_timeout_ms, @default_idle_timeout_ms)
  end

  # Get idle timeout from state, handling pools created before the field was added
  defp get_idle_timeout(state) do
    Map.get(state, :idle_timeout_ms) || default_idle_timeout_ms()
  end

  # Client API

  @doc """
  Start a new HTTP/2 connection pool.
  """
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    :gen_statem.start_link({:local, name}, __MODULE__, opts, [])
  end

  @doc """
  Make an async HTTP request using the HTTP/2 connection.

  Returns `{:ok, caller_ref}` immediately after sending the request.
  Completion is signaled via `completion_callback`.

  ## Options

  - `:tenant_id` - Tenant ID for certificate verification
  - `:response_callback` - Callback function for streaming responses. When provided,
    the function will be called with `{:status, status}`, `{:headers, headers}`, and
    `{:data, chunk}` tuples as the response streams in.
  - `:completion_callback` - Required. Called with `{:done, caller_ref, response_meta}`
    on success or `{:error, caller_ref, reason}` on failure.
  - `:caller_ref` - Optional reference for correlation (defaults to make_ref())
  """
  def request(pool, scheme, host, port, path, method, headers, body, opts) do
    caller_ref = Keyword.get(opts, :caller_ref, make_ref())
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    response_callback = Keyword.get(opts, :response_callback)
    completion_callback = Keyword.fetch!(opts, :completion_callback)

    :gen_statem.cast(
      pool,
      {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
       completion_callback, caller_ref}
    )

    {:ok, caller_ref}
  end

  @doc """
  Returns capacity info for this connection.

  Returns `{:ok, %{open_streams: n, max_streams: m}}` if connected,
  or `{:error, :not_connected}` if disconnected.

  Use this to check if a connection has room before sending a request.
  """
  def get_capacity(pool) do
    :gen_statem.call(pool, :get_capacity, 5000)
  catch
    :exit, _ -> {:error, :not_available}
  end

  @doc """
  Get capacity from ETS cache (fast, non-blocking).
  Returns `{:ok, open_streams, max_streams}` or `:not_found`.
  """
  def get_capacity_cached(pool_name) do
    case :ets.lookup(@capacity_ets, {:capacity, pool_name}) do
      [{{:capacity, ^pool_name}, open, max}] -> {:ok, open, max}
      [] -> :not_found
    end
  end

  # ETS capacity cache helpers

  defp update_ets_capacity(state) do
    open = map_size(state.requests)
    max = state.max_streams || state.max_concurrent_streams_fallback
    :ets.insert(@capacity_ets, {{:capacity, state.name}, open, max})
  end

  defp remove_ets_capacity(state) do
    :ets.delete(@capacity_ets, {:capacity, state.name})
  end

  # Signal completion to caller via callback
  defp signal_completion(callback, caller_ref, result) when is_function(callback, 1) do
    callback.({result, caller_ref})
  end

  defp signal_completion(nil, _caller_ref, _result) do
    # No callback provided, ignore
    :ok
  end

  # gen_statem callbacks

  @impl true
  def callback_mode, do: [:state_functions, :state_enter]

  @impl true
  def init(opts) do
    state = %__MODULE__{
      name: Keyword.fetch!(opts, :name),
      conn: nil,
      scheme: nil,
      host: nil,
      port: nil,
      requests: %{},
      connecting_from: nil,
      buffer: [],
      protocol: nil,
      last_used_at: nil,
      max_concurrent_streams_fallback: Keyword.get(opts, :max_concurrent_streams_fallback, 100),
      idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, default_idle_timeout_ms()),
      registry_key: Keyword.get(opts, :registry_key)
    }

    {:ok, :disconnected, state}
  end

  @impl true
  def terminate(_reason, _state_name, state) do
    # Clean up ETS entries on termination
    remove_ets_capacity(state)

    # Clean up registry entry if we have a registry key
    if state.registry_key do
      :ets.delete(@capacity_ets, state.registry_key)

      Logger.debug(
        "[HTTP/2] Pool terminated and cleaned up registry for #{state.host}:#{state.port}"
      )
    end

    :ok
  end

  # State: disconnected - no connection established

  def disconnected(:enter, _old_state, _state) do
    :keep_state_and_data
  end

  def disconnected(
        :cast,
        {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
         completion_callback, caller_ref},
        state
      ) do
    # Need to establish connection
    Logger.debug("HTTP/2 pool connecting to #{scheme}://#{host}:#{port}")

    case establish_connection(scheme, host, port, tenant_id) do
      {:ok, conn, "HTTP/1.1"} ->
        # Got HTTP/1.1 connection when we wanted HTTP/2
        # Close the connection and return error to trigger fallback
        Mint.HTTP.close(conn)
        Logger.debug("HTTP/2 pool got HTTP/1.1 connection, triggering fallback")

        signal_completion(
          completion_callback,
          caller_ref,
          {:error,
           %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}}
        )

        :keep_state_and_data

      {:ok, conn, protocol} ->
        # Connection established with HTTP/2, cache max_streams from server settings
        max_streams =
          Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams) ||
            state.max_concurrent_streams_fallback

        new_state = %{
          state
          | conn: conn,
            scheme: scheme,
            host: host,
            port: port,
            protocol: protocol,
            max_streams: max_streams
        }

        case make_request(conn, path, method, headers, body) do
          {:ok, conn, ref} ->
            # Track the request with callback info
            request_state = %{
              caller_ref: caller_ref,
              completion_callback: completion_callback,
              meta: %{},
              responses: [],
              callback: response_callback,
              bytes_received: 0,
              start_time: System.monotonic_time(:microsecond)
            }

            new_state = %{
              new_state
              | conn: conn,
                requests: Map.put(new_state.requests, ref, request_state)
            }

            # Update ETS capacity cache
            update_ets_capacity(new_state)

            {:next_state, :connected, new_state}

          {:error, conn, reason} ->
            # Request failed
            Logger.error("Failed to make request: #{inspect(reason)}")
            Mint.HTTP.close(conn)
            signal_completion(completion_callback, caller_ref, {:error, reason})
            {:keep_state, %{state | conn: nil}}
        end

      {:error, reason} ->
        # Connection failed
        Logger.error("Failed to connect: #{inspect(reason)}")
        signal_completion(completion_callback, caller_ref, {:error, reason})
        :keep_state_and_data
    end
  end

  def disconnected({:call, from}, :get_capacity, _state) do
    {:keep_state_and_data, [{:reply, from, {:error, :not_connected}}]}
  end

  def disconnected(:info, _msg, _state) do
    :keep_state_and_data
  end

  # State: connected - connection established and active

  def connected(:enter, _old_state, state) do
    # Set idle timeout if no pending requests
    if map_size(state.requests) == 0 do
      {:keep_state_and_data, [{:state_timeout, get_idle_timeout(state), :idle_check}]}
    else
      # Cancel any existing idle timeout when we have active requests
      {:keep_state_and_data, [{:state_timeout, :infinity, nil}]}
    end
  end

  def connected(
        :cast,
        {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
         completion_callback, caller_ref},
        state
      ) do
    request_params =
      {scheme, host, port, path, method, headers, body, tenant_id, response_callback,
       completion_callback, caller_ref}

    cond do
      not host_matches?(state, scheme, host, port) ->
        handle_host_mismatch(request_params, state)

      not connection_open?(state) ->
        handle_closed_connection(request_params, state)

      state.protocol == "HTTP/1.1" ->
        handle_http1_fallback(completion_callback, caller_ref, state)

      true ->
        handle_http2_request(request_params, state)
    end
  end

  def connected({:call, from}, :get_capacity, state) do
    if state.conn do
      open_streams = Mint.HTTP2.open_request_count(state.conn)

      # Use server-advertised value, falling back to configured default
      max_streams =
        Mint.HTTP2.get_server_setting(state.conn, :max_concurrent_streams) ||
          state.max_concurrent_streams_fallback

      {:keep_state_and_data,
       [{:reply, from, {:ok, %{open_streams: open_streams, max_streams: max_streams}}}]}
    else
      {:keep_state_and_data, [{:reply, from, {:error, :not_connected}}]}
    end
  end

  def connected(:info, message, state) do
    case Mint.HTTP.stream(state.conn, message) do
      {:ok, conn, responses} ->
        new_state = %{state | conn: conn}
        {final_state, actions} = handle_responses_with_state_check(new_state, responses)

        # Check connection status after processing responses (GOAWAY handling)
        cond do
          Mint.HTTP.open?(final_state.conn, :write) ->
            # Connection still fully open
            # Set idle timeout if no pending requests
            idle_action =
              if map_size(final_state.requests) == 0 do
                [{:state_timeout, get_idle_timeout(final_state), :idle_check}]
              else
                [{:state_timeout, :infinity, nil}]
              end

            {:keep_state, final_state, actions ++ idle_action}

          Mint.HTTP.open?(final_state.conn, :read) and map_size(final_state.requests) > 0 ->
            # GOAWAY received - can only read, still have pending requests
            {:next_state, :connected_read_only, final_state, actions}

          true ->
            # Connection fully closed
            if final_state.conn, do: Mint.HTTP.close(final_state.conn)
            remove_ets_capacity(final_state)
            {:next_state, :disconnected, %{final_state | conn: nil, requests: %{}}, actions}
        end

      {:error, conn, reason, responses} ->
        # Handle any responses we got before the error
        new_state = %{state | conn: conn}
        new_state = handle_responses_state(new_state, responses)

        # Emit telemetry for connection error
        :telemetry.execute(
          [:reactive_proxy, :pool, :connection_closed],
          %{count: 1},
          %{host: state.host, port: state.port, reason: :error, error: reason, protocol: :http2}
        )

        # Log error and close connection
        Logger.error("Connection error: #{inspect(reason)}")
        Mint.HTTP.close(conn)

        # Signal error to all pending requests via callbacks
        Enum.each(new_state.requests, fn {_ref, request_state} ->
          signal_completion(
            request_state.completion_callback,
            request_state.caller_ref,
            {:error, reason}
          )
        end)

        # Remove from ETS capacity cache on disconnect
        remove_ets_capacity(new_state)

        {:next_state, :disconnected, %{new_state | conn: nil, requests: %{}}}

      :unknown ->
        # Not a message for this connection
        :keep_state_and_data
    end
  end

  def connected(:state_timeout, :idle_check, state) do
    # Connection has been idle for too long with no requests
    # Stop the pool entirely so it can be recreated on demand
    Logger.debug(
      "[HTTP/2] Stopping idle pool for #{state.host}:#{state.port} after #{get_idle_timeout(state)}ms"
    )

    :telemetry.execute(
      [:reactive_proxy, :pool, :connection_closed],
      %{count: 1},
      %{host: state.host, port: state.port, reason: :idle_timeout, protocol: :http2}
    )

    if state.conn, do: Mint.HTTP.close(state.conn)
    remove_ets_capacity(state)

    # Stop the pool process entirely - it will be recreated on next request
    # This ensures clean registry state and avoids zombie disconnected pools
    {:stop, :normal}
  end

  # State: connected_read_only - GOAWAY received, draining pending requests
  # No new requests allowed, waiting for in-flight responses to complete

  def connected_read_only(:enter, _old_state, state) do
    Logger.debug(
      "[HTTP/2] Connection to #{state.host}:#{state.port} entering read-only mode (GOAWAY received)"
    )

    :telemetry.execute(
      [:reactive_proxy, :pool, :goaway],
      %{count: 1, pending_requests: map_size(state.requests)},
      %{host: state.host, port: state.port, protocol: :http2}
    )

    :keep_state_and_data
  end

  # Reject new requests when in read-only mode
  def connected_read_only(
        :cast,
        {:request, _scheme, _host, _port, _path, _method, _headers, _body, _tenant_id,
         _response_callback, completion_callback, caller_ref},
        _state
      ) do
    signal_completion(
      completion_callback,
      caller_ref,
      {:error, %Mint.HTTPError{reason: :read_only, module: Mint.HTTP2}}
    )

    :keep_state_and_data
  end

  def connected_read_only({:call, from}, :get_capacity, _state) do
    {:keep_state_and_data, [{:reply, from, {:error, :read_only}}]}
  end

  def connected_read_only(:info, message, state) do
    case Mint.HTTP.stream(state.conn, message) do
      {:ok, conn, responses} ->
        new_state = %{state | conn: conn}
        {final_state, _actions} = handle_responses_with_state_check(new_state, responses)

        # Check if we're done draining
        if map_size(final_state.requests) == 0 or not Mint.HTTP.open?(conn, :read) do
          Logger.debug("[HTTP/2] Finished draining connection to #{state.host}:#{state.port}")
          if final_state.conn, do: Mint.HTTP.close(final_state.conn)
          remove_ets_capacity(final_state)
          {:next_state, :disconnected, %{final_state | conn: nil, requests: %{}}}
        else
          {:keep_state, final_state}
        end

      {:error, conn, reason, responses} ->
        new_state = %{state | conn: conn}
        new_state = handle_responses_state(new_state, responses)

        Logger.error("[HTTP/2] Error while draining: #{inspect(reason)}")

        # Signal error to remaining pending requests
        Enum.each(new_state.requests, fn {_ref, request_state} ->
          signal_completion(
            request_state.completion_callback,
            request_state.caller_ref,
            {:error, reason}
          )
        end)

        Mint.HTTP.close(conn)
        remove_ets_capacity(new_state)
        {:next_state, :disconnected, %{new_state | conn: nil, requests: %{}}}

      :unknown ->
        :keep_state_and_data
    end
  end

  defp host_matches?(state, scheme, host, port) do
    state.scheme == scheme and state.host == host and state.port == port
  end

  defp connection_open?(state) do
    state.conn && Mint.HTTP.open?(state.conn)
  end

  defp handle_http1_fallback(completion_callback, caller_ref, state) do
    Mint.HTTP.close(state.conn)
    Logger.debug("HTTP/2 pool has HTTP/1.1 connection, triggering fallback")

    signal_completion(
      completion_callback,
      caller_ref,
      {:error, %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}}
    )

    {:next_state, :disconnected, %{state | conn: nil}}
  end

  defp handle_host_mismatch(
         {scheme, host, port, path, method, headers, body, tenant_id, response_callback,
          completion_callback, caller_ref},
         state
       ) do
    # Emit telemetry for connection closed due to host mismatch
    if state.conn do
      :telemetry.execute(
        [:reactive_proxy, :pool, :connection_closed],
        %{count: 1},
        %{
          host: state.host,
          port: state.port,
          reason: :host_mismatch,
          new_host: host,
          protocol: :http2
        }
      )

      Mint.HTTP.close(state.conn)
    end

    new_state = %{state | conn: nil, scheme: nil, host: nil, port: nil, protocol: nil}

    disconnected(
      :cast,
      {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
       completion_callback, caller_ref},
      new_state
    )
  end

  defp handle_closed_connection(
         {scheme, host, port, path, method, headers, body, tenant_id, response_callback,
          completion_callback, caller_ref},
         state
       ) do
    Logger.debug("HTTP/2 connection is closed, reconnecting")

    # Emit telemetry for connection closed (likely idle timeout from server)
    :telemetry.execute(
      [:reactive_proxy, :pool, :connection_closed],
      %{count: 1},
      %{host: state.host, port: state.port, reason: :idle_or_remote_close, protocol: :http2}
    )

    if state.conn, do: Mint.HTTP.close(state.conn)
    new_state = %{state | conn: nil}

    disconnected(
      :cast,
      {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
       completion_callback, caller_ref},
      new_state
    )
  end

  defp handle_http2_request(
         {scheme, host, port, path, method, headers, body, tenant_id, response_callback,
          completion_callback, caller_ref},
         state
       ) do
    case make_request(state.conn, path, method, headers, body) do
      {:ok, conn, ref} ->
        new_state =
          track_request(
            state,
            conn,
            ref,
            caller_ref,
            completion_callback,
            response_callback,
            tenant_id
          )

        {:keep_state, new_state}

      {:error, conn, %Mint.HTTPError{reason: :too_many_concurrent_requests} = reason} ->
        # Connection is at stream capacity but still healthy - don't close it
        # Just signal the error and let the caller try another connection
        Logger.debug("HTTP/2 connection at stream capacity for #{host}:#{port}")
        signal_completion(completion_callback, caller_ref, {:error, reason})
        {:keep_state, %{state | conn: conn}}

      {:error, conn, reason} ->
        Logger.error("Request failed: #{inspect(reason)}")
        Mint.HTTP.close(conn)

        retry_with_reconnect(
          scheme,
          host,
          port,
          path,
          method,
          headers,
          body,
          tenant_id,
          response_callback,
          completion_callback,
          caller_ref,
          state
        )
    end
  end

  defp track_request(
         state,
         conn,
         ref,
         caller_ref,
         completion_callback,
         response_callback,
         tenant_id
       ) do
    request_state = %{
      caller_ref: caller_ref,
      completion_callback: completion_callback,
      meta: %{},
      responses: [],
      callback: response_callback,
      bytes_received: 0,
      start_time: System.monotonic_time(:microsecond),
      tenant_id: tenant_id
    }

    new_state = %{
      state
      | conn: conn,
        requests: Map.put(state.requests, ref, request_state),
        last_used_at: System.monotonic_time()
    }

    # Update ETS capacity cache
    update_ets_capacity(new_state)

    new_state
  end

  defp retry_with_reconnect(
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         tenant_id,
         response_callback,
         completion_callback,
         caller_ref,
         state
       ) do
    case establish_connection(scheme, host, port, tenant_id) do
      {:ok, new_conn, protocol} ->
        case make_request(new_conn, path, method, headers, body) do
          {:ok, conn, ref} ->
            request_state = %{
              caller_ref: caller_ref,
              completion_callback: completion_callback,
              meta: %{},
              responses: [],
              callback: response_callback,
              bytes_received: 0,
              start_time: System.monotonic_time(:microsecond)
            }

            new_state = %{
              state
              | conn: conn,
                protocol: protocol,
                requests: %{ref => request_state},
                last_used_at: System.monotonic_time()
            }

            {:keep_state, new_state}

          {:error, _, reason} ->
            Mint.HTTP.close(new_conn)
            signal_completion(completion_callback, caller_ref, {:error, reason})
            {:next_state, :disconnected, %{state | conn: nil}}
        end

      {:error, reason} ->
        signal_completion(completion_callback, caller_ref, {:error, reason})
        {:next_state, :disconnected, %{state | conn: nil}}
    end
  end

  # Private functions

  defp establish_connection(scheme, host, port, tenant_id) do
    start_time = System.monotonic_time(:microsecond)

    conn_opts = [
      mode: :active,
      # Try HTTP/2 with fallback to HTTP/1.1
      protocols: [:http2, :http1],
      transport_opts: transport_opts(scheme, tenant_id, host)
    ]

    case Mint.HTTP.connect(scheme, host, port, conn_opts) do
      {:ok, conn} ->
        duration = System.monotonic_time(:microsecond) - start_time

        # Detect the negotiated protocol
        protocol =
          case Mint.HTTP.protocol(conn) do
            :http2 -> "HTTP/2"
            :http1 -> "HTTP/1.1"
            _ -> "HTTP/1.1"
          end

        # For HTTP/2 in active mode, drain any pending messages (SETTINGS, etc.)
        # that arrived during connection setup. This ensures Mint's state is
        # synchronized with the server before we make requests.
        conn =
          if protocol == "HTTP/2" do
            drain_pending_messages(conn)
          else
            conn
          end

        # Log server's max_concurrent_streams for HTTP/2 connections
        server_max_streams =
          if protocol == "HTTP/2" do
            Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams)
          end

        # Emit connect telemetry
        :telemetry.execute(
          [:reactive_proxy, :pool, :connect],
          %{duration: duration},
          %{host: host, port: port, protocol: protocol, scheme: scheme}
        )

        if server_max_streams do
          Logger.info(
            "[HTTP/2] Connected to #{host}:#{port}, server max_concurrent_streams: #{server_max_streams}"
          )
        else
          Logger.debug("Connected with protocol: #{protocol}")
        end

        {:ok, conn, protocol}

      {:error, reason} ->
        duration = System.monotonic_time(:microsecond) - start_time

        # Emit connect telemetry for failures too
        :telemetry.execute(
          [:reactive_proxy, :pool, :connect],
          %{duration: duration},
          %{host: host, port: port, protocol: nil, scheme: scheme, error: true}
        )

        {:error, reason}
    end
  end

  defp transport_opts(:https, tenant_id, hostname)
       when is_binary(tenant_id) and is_binary(hostname) do
    # Get SSL options from CertificateVerifier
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

    # Merge with HTTP/2-specific TLS options
    ssl_opts ++
      [
        # TLS 1.3 preferred - 1-RTT handshake vs 2-RTT for TLS 1.2
        versions: [:"tlsv1.3", :"tlsv1.2"],
        # TLS 1.3 session tickets for 0-RTT resumption
        session_tickets: :auto,
        # TLS 1.2 session resumption
        reuse_sessions: true,
        # ALPN for HTTP/2 negotiation
        alpn_advertised_protocols: ["h2", "http/1.1"],
        # Larger buffers for faster TLS handshakes
        sndbuf: 256 * 1024,
        recbuf: 256 * 1024,
        nodelay: true
      ]
  end

  defp transport_opts(:https, _tenant_id, _hostname) do
    # Fallback when tenant_id or hostname not available
    [
      verify: :verify_none,
      # TLS 1.3 preferred
      versions: [:"tlsv1.3", :"tlsv1.2"],
      # TLS 1.3 session tickets for 0-RTT resumption
      session_tickets: :auto,
      # TLS 1.2 session resumption
      reuse_sessions: true,
      alpn_advertised_protocols: ["h2", "http/1.1"],
      sndbuf: 256 * 1024,
      recbuf: 256 * 1024,
      nodelay: true
    ]
  end

  defp transport_opts(_scheme, _tenant_id, _hostname), do: []

  # List of headers that are forbidden in HTTP/2
  @forbidden_http2_headers [
    "connection",
    "keep-alive",
    "proxy-connection",
    "transfer-encoding",
    "upgrade",
    "host",
    # Special case: "te: trailers" is allowed
    "te"
  ]

  # HTTP/2 max frame size - use as chunk size for streaming
  @http2_max_frame_size 16_384
  # Threshold above which we use streaming mode (use slightly under initial window to be safe)
  @http2_streaming_threshold 60_000

  defp make_request(conn, path, method, headers, body) when is_function(body, 0) do
    # Handle streaming body function - collect all chunks first
    # HTTP/2 in Mint requires iodata, not streaming functions
    Logger.debug("[HTTP/2 Pool] Collecting streaming body for HTTP/2 request")

    case collect_streaming_body(body, []) do
      {:ok, collected_body} ->
        collected_binary = IO.iodata_to_binary(collected_body)
        Logger.debug("[HTTP/2 Pool] Collected #{byte_size(collected_binary)} bytes from stream")
        make_request(conn, path, method, headers, collected_binary)

      {:error, reason} ->
        Logger.error("[HTTP/2 Pool] Failed to collect streaming body: #{inspect(reason)}")
        {:error, conn, {:stream_collection_failed, reason}}
    end
  end

  defp make_request(conn, path, method, headers, body) when is_binary(body) do
    method = normalize_method(method)
    filtered_headers = filter_http2_headers(headers)

    # For large bodies, use streaming mode to handle HTTP/2 flow control
    if byte_size(body) > @http2_streaming_threshold do
      Logger.debug("[HTTP/2 Pool] Large body (#{byte_size(body)} bytes), using streaming mode")

      make_streaming_request(conn, path, method, filtered_headers, body)
    else
      Logger.debug("[HTTP/2 Pool] Making request: method=#{method}, path=#{path}")
      Logger.debug("[HTTP/2 Pool] Headers being sent to Mint: #{inspect(filtered_headers)}")

      case Mint.HTTP.request(conn, method, path, filtered_headers, body) do
        {:ok, conn, ref} ->
          {:ok, conn, ref}

        {:error, conn, reason} ->
          {:error, conn, reason}
      end
    end
  end

  defp make_request(conn, path, method, headers, body) do
    method = normalize_method(method)

    # Filter out HTTP/1.1-only headers that are forbidden in HTTP/2
    filtered_headers = filter_http2_headers(headers)

    Logger.debug("[HTTP/2 Pool] Making request: method=#{method}, path=#{path}")
    Logger.debug("[HTTP/2 Pool] Headers being sent to Mint: #{inspect(filtered_headers)}")

    case Mint.HTTP.request(conn, method, path, filtered_headers, body) do
      {:ok, conn, ref} ->
        {:ok, conn, ref}

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end

  # Streaming request for large bodies with HTTP/2 flow control handling
  defp make_streaming_request(conn, path, method, headers, body) do
    # Open request in streaming mode
    case Mint.HTTP.request(conn, method, path, headers, :stream) do
      {:ok, conn, ref} ->
        # Stream body in chunks with flow control
        case stream_body_with_flow_control(conn, ref, body) do
          {:ok, conn} ->
            {:ok, conn, ref}

          {:error, conn, reason} ->
            {:error, conn, reason}
        end

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end

  # Stream body data in chunks, handling flow control
  defp stream_body_with_flow_control(conn, ref, <<>>) do
    # All body data sent, signal end of stream
    case Mint.HTTP.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> {:ok, conn}
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  defp stream_body_with_flow_control(conn, ref, body) do
    # Use deadline-based approach for flow control handling
    # Allow up to 30 seconds total for streaming large bodies
    deadline = System.monotonic_time(:millisecond) + 30_000
    stream_body_with_deadline(conn, ref, body, deadline)
  end

  defp stream_body_with_deadline(conn, ref, <<>>, _deadline) do
    # All body data sent, signal end of stream
    case Mint.HTTP.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> {:ok, conn}
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  defp stream_body_with_deadline(conn, ref, body, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, conn, {:flow_control_timeout, "deadline exceeded streaming body"}}
    else
      # Send in small chunks to work with flow control
      chunk_size = min(@http2_max_frame_size, byte_size(body))
      <<chunk::binary-size(chunk_size), rest::binary>> = body

      case send_chunk_with_flow_control(conn, ref, chunk, deadline) do
        {:ok, conn} ->
          stream_body_with_deadline(conn, ref, rest, deadline)

        {:error, conn, reason} ->
          {:error, conn, reason}
      end
    end
  end

  # Send a single chunk, handling flow control by waiting for WINDOW_UPDATE if needed
  defp send_chunk_with_flow_control(conn, ref, chunk, deadline) do
    case Mint.HTTP.stream_request_body(conn, ref, chunk) do
      {:ok, conn} ->
        {:ok, conn}

      {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, what, size}}} ->
        # Flow control window exhausted, wait for WINDOW_UPDATE from server
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, conn, {:flow_control_timeout, "deadline exceeded waiting for WINDOW_UPDATE"}}
        else
          Logger.debug(
            "HTTP/2 flow control: #{what} window exhausted (#{size} bytes), waiting for WINDOW_UPDATE"
          )

          # Wait up to 2 seconds for WINDOW_UPDATE, or remaining time if less
          wait_timeout = min(2000, remaining)

          case wait_for_window_update(conn, ref, wait_timeout) do
            {:ok, conn} ->
              # Retry sending the chunk
              send_chunk_with_flow_control(conn, ref, chunk, deadline)

            {:error, conn, reason} ->
              {:error, conn, reason}
          end
        end

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end

  # Wait for WINDOW_UPDATE frames from the server
  # Mint automatically updates window sizes when processing messages via stream/2
  # We also check for stream errors (RST_STREAM) which would invalidate the ref
  defp wait_for_window_update(conn, _ref, timeout_ms) when timeout_ms <= 0 do
    {:error, conn, {:flow_control_timeout, "timeout waiting for WINDOW_UPDATE"}}
  end

  defp wait_for_window_update(conn, ref, timeout_ms) do
    start = System.monotonic_time(:millisecond)

    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            # Check if any response indicates a stream error for our ref
            case check_for_stream_error(responses, ref) do
              {:error, reason} ->
                Logger.warning("HTTP/2 stream error during flow control wait: #{inspect(reason)}")
                {:error, conn, {:stream_error, reason}}

              :ok ->
                # Successfully processed frames - Mint handles WINDOW_UPDATE internally
                {:ok, conn}
            end

          {:error, conn, reason, _responses} ->
            {:error, conn, reason}

          :unknown ->
            # Not a Mint message, keep waiting with remaining time
            elapsed = System.monotonic_time(:millisecond) - start
            wait_for_window_update(conn, ref, timeout_ms - elapsed)
        end
    after
      timeout_ms ->
        {:error, conn,
         {:flow_control_timeout, "no WINDOW_UPDATE received within #{timeout_ms}ms"}}
    end
  end

  # Check responses for stream-level errors (RST_STREAM, etc.)
  defp check_for_stream_error(responses, ref) do
    Enum.find_value(responses, :ok, fn
      {:error, ^ref, reason} -> {:error, reason}
      _ -> nil
    end)
  end

  # Drain any pending messages from the mailbox after connection setup
  # This is important for HTTP/2 in active mode to process SETTINGS frames
  defp drain_pending_messages(conn) do
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, _responses} ->
            # Process more messages if available
            drain_pending_messages(conn)

          {:error, conn, _reason, _responses} ->
            # Connection error, return current state
            conn

          :unknown ->
            # Not a Mint message, continue draining
            drain_pending_messages(conn)
        end
    after
      0 ->
        # No more messages, return the connection
        conn
    end
  end

  # Collect all chunks from a streaming body function
  defp collect_streaming_body(stream_fn, acc) do
    case stream_fn.() do
      {:ok, chunk, next_fn} when is_binary(chunk) ->
        collect_streaming_body(next_fn, [chunk | acc])

      :eof ->
        # Reverse to maintain order and return
        {:ok, Enum.reverse(acc)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp filter_http2_headers(headers) do
    Enum.reject(headers, fn {name, value} ->
      lower_name = String.downcase(name)

      cond do
        # Check if it's a forbidden header
        lower_name in @forbidden_http2_headers ->
          # Special case: "te: trailers" is allowed
          if lower_name == "te" do
            String.downcase(value) != "trailers"
          else
            true
          end

        # Also filter out accept-encoding to avoid compressed responses
        # that Chrome won't decompress
        lower_name == "accept-encoding" ->
          true

        true ->
          false
      end
    end)
  end

  defp normalize_method(method) when is_binary(method), do: String.upcase(method)

  defp normalize_method(method) when is_atom(method),
    do: method |> Atom.to_string() |> String.upcase()

  # Process responses and return {state, actions} tuple for use with state transitions
  defp handle_responses_with_state_check(state, responses) do
    new_state = handle_responses_state(state, responses)

    # Check for completed requests
    {completed, pending} =
      Map.split_with(new_state.requests, fn {_ref, request_state} ->
        Enum.any?(request_state.responses, fn
          {:done, _} -> true
          _ -> false
        end)
      end)

    # Signal completion for completed requests via callbacks
    Enum.each(completed, fn {_ref, request_state} ->
      response =
        if request_state.callback do
          build_streaming_response_summary(
            request_state.meta,
            request_state.bytes_received,
            state.protocol,
            state.host
          )
        else
          build_response(
            request_state.meta,
            request_state.responses,
            state.protocol,
            state.host
          )
        end

      if start_time = Map.get(request_state, :start_time) do
        duration = System.monotonic_time(:microsecond) - start_time
        status = Map.get(request_state.meta, :status, 0)

        :telemetry.execute(
          [:reactive_proxy, :pool, :request],
          %{duration: duration},
          %{
            host: state.host,
            port: state.port,
            status: status,
            protocol: :http2,
            tenant_id: Map.get(request_state, :tenant_id)
          }
        )
      end

      signal_completion(
        request_state.completion_callback,
        request_state.caller_ref,
        {:ok, response}
      )
    end)

    final_state = %{new_state | requests: pending}

    if map_size(completed) > 0 do
      update_ets_capacity(final_state)
    end

    {final_state, []}
  end

  defp handle_responses_state(state, responses) do
    Enum.reduce(responses, state, fn response, acc_state ->
      case response do
        {:status, ref, status} ->
          update_request(acc_state, ref, fn request_state ->
            # Call callback if present
            if request_state.callback do
              request_state.callback.({:status, status})
            end

            %{
              request_state
              | meta: Map.put(request_state.meta, :status, status),
                responses: request_state.responses ++ [{:status, status}]
            }
          end)

        {:headers, ref, headers} ->
          update_request(acc_state, ref, fn request_state ->
            # Call callback if present
            if request_state.callback do
              request_state.callback.({:headers, headers})
            end

            existing_headers = Map.get(request_state.meta, :headers, [])

            %{
              request_state
              | meta: Map.put(request_state.meta, :headers, existing_headers ++ headers),
                responses: request_state.responses ++ [{:headers, headers}]
            }
          end)

        {:data, ref, data} ->
          update_request(acc_state, ref, fn request_state ->
            # Call callback if present
            if request_state.callback do
              request_state.callback.({:data, data})
            end

            %{
              request_state
              | responses: request_state.responses ++ [{:data, data}],
                bytes_received: request_state.bytes_received + byte_size(data)
            }
          end)

        {:done, ref} ->
          update_request(acc_state, ref, fn request_state ->
            %{request_state | responses: request_state.responses ++ [{:done, ref}]}
          end)

        {:error, ref, error} ->
          # Error response means the request is done - complete it immediately
          update_request(acc_state, ref, fn request_state ->
            # Add both the error and a synthetic done marker to complete the request
            %{
              request_state
              | responses: request_state.responses ++ [{:error, error}, {:done, ref}]
            }
          end)

        _ ->
          acc_state
      end
    end)
  end

  defp update_request(state, ref, fun) do
    case Map.get(state.requests, ref) do
      nil ->
        state

      request_data ->
        %{state | requests: Map.put(state.requests, ref, fun.(request_data))}
    end
  end

  defp build_response(meta, responses, protocol, host) do
    # Check if this is an error response
    error =
      Enum.find(responses, fn
        {:error, _} -> true
        _ -> false
      end)

    case error do
      {:error, error_reason} ->
        # Return an error response for protocol errors
        Logger.warning("HTTP/2 request failed with error: #{inspect(error_reason)}")

        %Req.Response{
          # Indicates connection/protocol error
          status: 0,
          headers: %{},
          body: "",
          private: %{
            protocol_version: protocol,
            mint_detected: true,
            connection_type: :multiplexed,
            host: host,
            http2_multiplexed: protocol == "HTTP/2",
            error: error_reason
          }
        }

      nil ->
        # Normal response processing
        # Extract body from data responses
        body =
          responses
          |> Enum.filter(fn
            {:data, _} -> true
            _ -> false
          end)
          |> Enum.map_join(fn {:data, data} -> data end)

        # Convert headers to map format
        headers_map =
          Map.get(meta, :headers, [])
          |> Enum.reduce(%{}, fn {key, value}, acc ->
            key_lower = String.downcase(key)
            Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
          end)

        %Req.Response{
          status: Map.get(meta, :status, 200),
          headers: headers_map,
          body: body,
          private: %{
            protocol_version: protocol,
            mint_detected: true,
            connection_type: :multiplexed,
            host: host,
            http2_multiplexed: protocol == "HTTP/2"
          }
        }
    end
  end

  defp build_streaming_response_summary(meta, bytes_received, protocol, host) do
    # Convert headers to map format
    headers_map =
      Map.get(meta, :headers, [])
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        key_lower = String.downcase(key)
        Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
      end)

    %Req.Response{
      status: Map.get(meta, :status, 200),
      headers: headers_map,
      # Empty body for streaming - body was sent via callback
      body: "",
      private: %{
        protocol_version: protocol,
        mint_detected: true,
        connection_type: :multiplexed,
        host: host,
        http2_multiplexed: protocol == "HTTP/2",
        # Include streaming metadata
        streaming: true,
        bytes_received: bytes_received
      }
    }
  end
end
