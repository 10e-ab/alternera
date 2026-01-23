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
  # Call timeout for request acceptance - short since we pre-check capacity
  @call_timeout 5000

  def request(pool, scheme, host, port, path, method, headers, body, opts) do
    caller_ref = Keyword.get(opts, :caller_ref, make_ref())
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    response_callback = Keyword.get(opts, :response_callback)
    completion_callback = Keyword.fetch!(opts, :completion_callback)

    # Pre-check capacity via ETS (fast, non-blocking) before making call
    # This prevents calls from queueing behind :info messages when pool is busy
    # Use 80% threshold to reduce race conditions where many requests pass ETS
    # check but then get rejected by pool's actual capacity check
    case get_capacity_cached(pool) do
      {:ok, open_streams, max_streams} when open_streams >= max_streams * 0.8 ->
        # At or near stream capacity - reject immediately without calling
        {:error, :too_many_concurrent_requests}

      _ ->
        # Has capacity or unknown - proceed with call
        do_request_call(
          pool,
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
          caller_ref
        )
    end
  end

  defp do_request_call(
         pool,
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
         caller_ref
       ) do
    try do
      :gen_statem.call(
        pool,
        {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
         completion_callback, caller_ref},
        @call_timeout
      )
    catch
      :exit, {:noproc, _} ->
        Logger.warning("[HTTP/2 Pool] Call to dead pool #{pool} for #{host}:#{port}")
        {:error, :noproc}

      :exit, {:timeout, _} ->
        Logger.warning("[HTTP/2 Pool] Call timeout for #{pool} (#{host}:#{port})")
        {:error, :timeout}

      :exit, reason ->
        Logger.warning("[HTTP/2 Pool] Call failed for #{pool}: #{inspect(reason)}")
        {:error, reason}
    end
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
    # Log errors for debugging
    case result do
      {:error, reason} ->
        Logger.debug("[HTTP/2 Pool] Signaling completion with error: #{inspect(reason)}")

      _ ->
        :ok
    end

    callback.({result, caller_ref})
  end

  defp signal_completion(nil, _caller_ref, _result) do
    # No callback provided, ignore
    Logger.warning("[HTTP/2 Pool] signal_completion called with nil callback")
    :ok
  end

  # Signal data activity to caller so it can reset timeout
  # This enables activity-based timeout: timeout only triggers when no data received
  defp signal_activity(callback, caller_ref, bytes) when is_function(callback, 1) do
    callback.({:activity, caller_ref, bytes})
  end

  defp signal_activity(nil, _caller_ref, _bytes), do: :ok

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

    # Initialize ETS capacity immediately so pool is discoverable for selection
    # before any requests are made. Shows as {0 open, max_fallback} initially.
    update_ets_capacity(state)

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
    Logger.debug("[HTTP/2 Pool] DISCONNECTED CAST: #{host}:#{port}#{path} - will connect first")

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

          {:ok_streaming, conn, ref, stream_fn} ->
            # Streaming body - track request and spawn body streamer
            request_state = %{
              caller_ref: caller_ref,
              completion_callback: completion_callback,
              meta: %{},
              responses: [],
              callback: response_callback,
              bytes_received: 0,
              start_time: System.monotonic_time(:microsecond),
              streaming_body: true
            }

            new_state = %{
              new_state
              | conn: conn,
                requests: Map.put(new_state.requests, ref, request_state)
            }

            update_ets_capacity(new_state)

            # Spawn body streamer process
            pool = self()
            spawn_body_streamer(pool, ref, stream_fn)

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

  # Call-based request handler for disconnected state - connect first, then make request
  def disconnected(
        {:call, from},
        {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
         completion_callback, caller_ref},
        state
      ) do
    Logger.debug("[HTTP/2 Pool] DISCONNECTED CALL: #{host}:#{port}#{path} - will connect first")

    case establish_connection(scheme, host, port, tenant_id) do
      {:ok, conn, "HTTP/1.1"} ->
        # Got HTTP/1.1 connection when we wanted HTTP/2
        Mint.HTTP.close(conn)
        Logger.debug("HTTP/2 pool got HTTP/1.1 connection, triggering fallback")

        {:keep_state_and_data,
         [
           {:reply, from,
            {:error,
             %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}}}
         ]}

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
              start_time: System.monotonic_time(:microsecond),
              tenant_id: tenant_id
            }

            new_state = %{
              new_state
              | conn: conn,
                requests: Map.put(new_state.requests, ref, request_state)
            }

            # Update ETS capacity cache
            update_ets_capacity(new_state)

            {:next_state, :connected, new_state, [{:reply, from, {:ok, caller_ref}}]}

          {:ok_streaming, conn, ref, stream_fn} ->
            # Streaming body - track request and spawn body streamer
            request_state = %{
              caller_ref: caller_ref,
              completion_callback: completion_callback,
              meta: %{},
              responses: [],
              callback: response_callback,
              bytes_received: 0,
              start_time: System.monotonic_time(:microsecond),
              tenant_id: tenant_id,
              streaming_body: true
            }

            new_state = %{
              new_state
              | conn: conn,
                requests: Map.put(new_state.requests, ref, request_state)
            }

            update_ets_capacity(new_state)

            # Spawn body streamer process
            pool = self()
            spawn_body_streamer(pool, ref, stream_fn)

            {:next_state, :connected, new_state, [{:reply, from, {:ok, caller_ref}}]}

          {:error, conn, reason} ->
            # Request failed
            Logger.error("Failed to make request: #{inspect(reason)}")
            Mint.HTTP.close(conn)
            {:keep_state, %{state | conn: nil}, [{:reply, from, {:error, reason}}]}
        end

      {:error, reason} ->
        # Connection failed
        Logger.error("Failed to connect: #{inspect(reason)}")
        {:keep_state_and_data, [{:reply, from, {:error, reason}}]}
    end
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

    # Before making a request, drain any pending messages to detect server-initiated closes.
    # This is critical for detecting dead connections from previous load test runs.
    state = validate_connection_state(state)

    cond do
      not host_matches?(state, scheme, host, port) ->
        Logger.warning("[HTTP/2 Pool] Request rejected: host mismatch for #{host}:#{port}")

        handle_host_mismatch(request_params, state)

      not connection_open?(state) ->
        Logger.warning("[HTTP/2 Pool] Request rejected: connection not open for #{host}:#{port}")

        handle_closed_connection(request_params, state)

      state.protocol == "HTTP/1.1" ->
        Logger.warning("[HTTP/2 Pool] Request rejected: HTTP/1.1 fallback for #{host}:#{port}")

        handle_http1_fallback(completion_callback, caller_ref, state)

      true ->
        handle_http2_request(request_params, state)
    end
  end

  # Call-based request handler - provides backpressure by synchronously accepting/rejecting
  def connected(
        {:call, from},
        {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
         completion_callback, caller_ref},
        state
      ) do
    # Before making a request, drain any pending messages to detect server-initiated closes.
    state = validate_connection_state(state)

    cond do
      not host_matches?(state, scheme, host, port) ->
        Logger.warning("[HTTP/2 Pool] Request rejected: host mismatch for #{host}:#{port}")
        {:keep_state, state, [{:reply, from, {:error, :host_mismatch}}]}

      not connection_open?(state) ->
        # Connection was detected as closed - transition to disconnected to trigger reconnection
        Logger.warning(
          "[HTTP/2 Pool] Connection closed, transitioning to disconnected for #{host}:#{port}"
        )

        {:next_state, :disconnected, state, [{:reply, from, {:error, :not_connected}}]}

      state.protocol == "HTTP/1.1" ->
        Logger.warning("[HTTP/2 Pool] Request rejected: HTTP/1.1 fallback for #{host}:#{port}")

        {:keep_state, state,
         [
           {:reply, from,
            {:error,
             %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}}}
         ]}

      true ->
        # Check stream capacity before accepting
        pending_count = map_size(state.requests)
        max_streams = state.max_streams || state.max_concurrent_streams_fallback

        if pending_count >= max_streams do
          {:keep_state, state,
           [
             {:reply, from,
              {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests, module: Mint.HTTP2}}}
           ]}
        else
          # Accept the request - make it now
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

              # Reply with success - request is now in flight
              {:keep_state, new_state, [{:reply, from, {:ok, caller_ref}}]}

            {:error, conn, %Mint.HTTPError{reason: :too_many_concurrent_requests} = reason} ->
              # Stream capacity race condition - reply with error
              {:keep_state, %{state | conn: conn}, [{:reply, from, {:error, reason}}]}

            {:error, conn, reason} ->
              Logger.error("Request failed: #{inspect(reason)}")
              Mint.HTTP.close(conn)

              {:next_state, :disconnected, %{state | conn: nil},
               [{:reply, from, {:error, reason}}]}
          end
        end
    end
  end

  def connected({:call, from}, :get_capacity, state) do
    # Validate connection state before reporting capacity
    state = validate_connection_state(state)

    if state.conn && Mint.HTTP.open?(state.conn) do
      open_streams = Mint.HTTP2.open_request_count(state.conn)

      # Use server-advertised value, falling back to configured default
      max_streams =
        Mint.HTTP2.get_server_setting(state.conn, :max_concurrent_streams) ||
          state.max_concurrent_streams_fallback

      {:keep_state, state,
       [{:reply, from, {:ok, %{open_streams: open_streams, max_streams: max_streams}}}]}
    else
      # Connection was closed - transition to disconnected and report error
      {:next_state, :disconnected, %{state | conn: nil, requests: %{}},
       [{:reply, from, {:error, :not_connected}}]}
    end
  end

  # Handle streaming body chunk from body streamer process
  def connected(:cast, {:stream_body_chunk, request_ref, chunk}, state) do
    case Map.get(state.requests, request_ref) do
      nil ->
        # Request already completed or errored - ignore chunk
        Logger.debug("[HTTP/2 Pool] Ignoring body chunk for unknown request")
        :keep_state_and_data

      _request_state ->
        # Stream the chunk to the upstream server
        case Mint.HTTP.stream_request_body(state.conn, request_ref, chunk) do
          {:ok, conn} ->
            {:keep_state, %{state | conn: conn}}

          {:error, conn, reason} ->
            Logger.error("[HTTP/2 Pool] Failed to stream body chunk: #{inspect(reason)}")
            # The request will eventually fail - update connection state
            {:keep_state, %{state | conn: conn}}
        end
    end
  end

  # Handle end of streaming body
  def connected(:cast, {:stream_body_eof, request_ref}, state) do
    case Map.get(state.requests, request_ref) do
      nil ->
        # Request already completed or errored - ignore
        Logger.debug("[HTTP/2 Pool] Ignoring body EOF for unknown request")
        :keep_state_and_data

      _request_state ->
        # Send end-of-body signal to upstream
        case Mint.HTTP.stream_request_body(state.conn, request_ref, :eof) do
          {:ok, conn} ->
            Logger.debug("[HTTP/2 Pool] Body streaming complete for request")
            {:keep_state, %{state | conn: conn}}

          {:error, conn, reason} ->
            Logger.error("[HTTP/2 Pool] Failed to send body EOF: #{inspect(reason)}")
            {:keep_state, %{state | conn: conn}}
        end
    end
  end

  # Handle streaming body error
  def connected(:cast, {:stream_body_error, request_ref, reason}, state) do
    case Map.get(state.requests, request_ref) do
      nil ->
        # Request already completed - ignore
        :keep_state_and_data

      request_state ->
        # Signal error to caller and clean up request
        Logger.error("[HTTP/2 Pool] Body streaming failed: #{inspect(reason)}")

        signal_completion(
          request_state.completion_callback,
          request_state.caller_ref,
          {:error, {:body_stream_error, reason}}
        )

        # Cancel the request stream if possible
        new_conn =
          case Mint.HTTP2.cancel_request(state.conn, request_ref) do
            {:ok, conn} -> conn
            {:error, conn, _} -> conn
          end

        new_state = %{
          state
          | conn: new_conn,
            requests: Map.delete(state.requests, request_ref)
        }

        update_ets_capacity(new_state)
        {:keep_state, new_state}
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

  # Reject new requests when in read-only mode (cast)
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

  # Reject new requests when in read-only mode (call)
  def connected_read_only(
        {:call, from},
        {:request, _scheme, _host, _port, _path, _method, _headers, _body, _tenant_id,
         _response_callback, _completion_callback, _caller_ref},
        _state
      ) do
    {:keep_state_and_data,
     [{:reply, from, {:error, %Mint.HTTPError{reason: :read_only, module: Mint.HTTP2}}}]}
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

  # Process any pending socket messages to detect server-initiated closes.
  # This is critical for reused connections - the server may have closed
  # the connection (e.g., mock server shutdown between load test runs)
  # but we won't know until we process the pending TCP FIN/RST messages.
  defp validate_connection_state(%{conn: nil} = state), do: state

  defp validate_connection_state(state) do
    # IMPORTANT: Only match socket messages (SSL/TCP), NOT gen_statem cast messages!
    # Previously this matched any message, which caused cast messages to be consumed
    # and discarded when Mint.HTTP.stream returned :unknown.
    receive do
      {:ssl, _socket, _data} = message ->
        process_socket_message_for_validation(state, message)

      {:tcp, _socket, _data} = message ->
        process_socket_message_for_validation(state, message)

      {:ssl_closed, _socket} = message ->
        process_socket_message_for_validation(state, message)

      {:tcp_closed, _socket} = message ->
        process_socket_message_for_validation(state, message)

      {:ssl_error, _socket, _reason} = message ->
        process_socket_message_for_validation(state, message)

      {:tcp_error, _socket, _reason} = message ->
        process_socket_message_for_validation(state, message)
    after
      0 ->
        # No pending socket messages, connection state is current
        state
    end
  end

  defp process_socket_message_for_validation(state, message) do
    case Mint.HTTP.stream(state.conn, message) do
      {:ok, conn, responses} ->
        new_state = %{state | conn: conn}
        new_state = handle_responses_state(new_state, responses)

        # Check if connection is still open after processing
        if Mint.HTTP.open?(conn) do
          # Recursively process more pending messages
          validate_connection_state(new_state)
        else
          # Connection was closed by server
          Logger.warning(
            "[HTTP/2 Pool] Connection CLOSED by server during validation for #{state.host}:#{state.port}"
          )

          :telemetry.execute(
            [:reactive_proxy, :pool, :connection_closed],
            %{count: 1},
            %{
              host: state.host,
              port: state.port,
              reason: :server_closed_detected,
              protocol: :http2
            }
          )

          Mint.HTTP.close(conn)
          remove_ets_capacity(new_state)
          %{new_state | conn: nil}
        end

      {:error, conn, reason, responses} ->
        new_state = %{state | conn: conn}
        new_state = handle_responses_state(new_state, responses)

        Logger.debug("[HTTP/2] Connection error detected during validation: #{inspect(reason)}")

        :telemetry.execute(
          [:reactive_proxy, :pool, :connection_closed],
          %{count: 1},
          %{
            host: state.host,
            port: state.port,
            reason: :error_detected,
            error: reason,
            protocol: :http2
          }
        )

        Mint.HTTP.close(conn)
        remove_ets_capacity(new_state)
        %{new_state | conn: nil, requests: %{}}

      :unknown ->
        # Should not happen since we only match socket messages, but handle it just in case
        Logger.warning("[HTTP/2 Pool] Unexpected :unknown from Mint for message type")
        state
    end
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
         {_scheme, _host, _port, _path, _method, _headers, _body, _tenant_id, _response_callback,
          completion_callback, caller_ref},
         state
       ) do
    Logger.warning(
      "[HTTP/2 Pool] Connection closed, transitioning to disconnected for #{state.host}:#{state.port}"
    )

    # Emit telemetry for connection closed (likely idle timeout from server)
    :telemetry.execute(
      [:reactive_proxy, :pool, :connection_closed],
      %{count: 1},
      %{host: state.host, port: state.port, reason: :idle_or_remote_close, protocol: :http2}
    )

    if state.conn, do: Mint.HTTP.close(state.conn)
    new_state = %{state | conn: nil}

    # Signal error to caller - they will retry with another pool or create a new one
    signal_completion(completion_callback, caller_ref, {:error, :not_connected})

    # Transition to disconnected state - next request will trigger reconnection
    {:next_state, :disconnected, new_state}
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

      {:ok_streaming, conn, ref, stream_fn} ->
        # Streaming body - track request and spawn body streamer process
        new_state =
          track_request(
            state,
            conn,
            ref,
            caller_ref,
            completion_callback,
            response_callback,
            tenant_id,
            %{streaming_body: true}
          )

        # Spawn a process to stream body chunks
        # This process reads from the client socket and sends chunks via cast
        pool = self()
        spawn_body_streamer(pool, ref, stream_fn)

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
         tenant_id,
         extra \\ %{}
       ) do
    request_state =
      %{
        caller_ref: caller_ref,
        completion_callback: completion_callback,
        meta: %{},
        responses: [],
        callback: response_callback,
        bytes_received: 0,
        start_time: System.monotonic_time(:microsecond),
        tenant_id: tenant_id
      }
      |> Map.merge(extra)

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

          {:ok_streaming, conn, ref, stream_fn} ->
            # Streaming body - track request and spawn body streamer
            request_state = %{
              caller_ref: caller_ref,
              completion_callback: completion_callback,
              meta: %{},
              responses: [],
              callback: response_callback,
              bytes_received: 0,
              start_time: System.monotonic_time(:microsecond),
              streaming_body: true
            }

            new_state = %{
              state
              | conn: conn,
                protocol: protocol,
                requests: %{ref => request_state},
                last_used_at: System.monotonic_time()
            }

            # Spawn body streamer process
            pool = self()
            spawn_body_streamer(pool, ref, stream_fn)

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

  defp make_request(conn, path, method, headers, body) when is_function(body, 0) do
    # Handle streaming body function - open request with :stream body
    # Then return the stream function so caller can spawn a process to stream chunks
    # This avoids buffering entire upload in memory
    Logger.debug("[HTTP/2 Pool] Opening streaming request for HTTP/2")

    method = normalize_method(method)
    filtered_headers = filter_http2_headers(headers)

    case Mint.HTTP.request(conn, method, path, filtered_headers, :stream) do
      {:ok, conn, ref} ->
        # Return special tuple indicating streaming is needed
        {:ok_streaming, conn, ref, body}

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end

  defp make_request(conn, path, method, headers, body) when is_binary(body) do
    method = normalize_method(method)
    filtered_headers = filter_http2_headers(headers)

    # NOTE: Previously used streaming mode for large bodies (>60KB) with flow control handling.
    # This was removed because the blocking receive in wait_for_window_update blocked the
    # entire gen_statem, causing all requests on that connection to timeout.
    # Mint handles flow control internally - just send the body directly.
    Mint.HTTP.request(conn, method, path, filtered_headers, body)
  end

  defp make_request(conn, path, method, headers, body) do
    method = normalize_method(method)

    # Filter out HTTP/1.1-only headers that are forbidden in HTTP/2
    filtered_headers = filter_http2_headers(headers)

    Mint.HTTP.request(conn, method, path, filtered_headers, body)
  end

  # Drain any pending socket messages from the mailbox after connection setup
  # This is important for HTTP/2 in active mode to process SETTINGS frames
  # IMPORTANT: Only match socket messages, NOT gen_statem cast messages!
  defp drain_pending_messages(conn) do
    receive do
      {:ssl, _socket, _data} = message ->
        process_drain_message(conn, message)

      {:tcp, _socket, _data} = message ->
        process_drain_message(conn, message)

      {:ssl_closed, _socket} = message ->
        process_drain_message(conn, message)

      {:tcp_closed, _socket} = message ->
        process_drain_message(conn, message)

      {:ssl_error, _socket, _reason} = message ->
        process_drain_message(conn, message)

      {:tcp_error, _socket, _reason} = message ->
        process_drain_message(conn, message)
    after
      0 ->
        # No more socket messages, return the connection
        conn
    end
  end

  defp process_drain_message(conn, message) do
    case Mint.HTTP.stream(conn, message) do
      {:ok, conn, _responses} ->
        # Process more messages if available
        drain_pending_messages(conn)

      {:error, conn, _reason, _responses} ->
        # Connection error, return current state
        conn

      :unknown ->
        # Should not happen since we only match socket messages
        Logger.warning("[HTTP/2 Pool] Unexpected :unknown during drain for socket message")
        conn
    end
  end

  # Spawn a process to stream body chunks from the client socket to the HTTP/2 connection
  # This process reads chunks from the body function and sends them via cast to the gen_statem
  # which then forwards them to the upstream server via Mint.HTTP.stream_request_body/3
  defp spawn_body_streamer(pool, request_ref, stream_fn) do
    spawn(fn ->
      stream_body_chunks_to_pool(pool, request_ref, stream_fn)
    end)
  end

  defp stream_body_chunks_to_pool(pool, request_ref, stream_fn) do
    case stream_fn.() do
      {:ok, chunk, next_fn} when is_binary(chunk) ->
        # Send chunk to pool via cast (non-blocking)
        :gen_statem.cast(pool, {:stream_body_chunk, request_ref, chunk})
        # Continue with next chunk
        stream_body_chunks_to_pool(pool, request_ref, next_fn)

      :eof ->
        # Signal end of body
        :gen_statem.cast(pool, {:stream_body_eof, request_ref})

      {:error, reason} ->
        # Signal error
        Logger.error("[HTTP/2 Pool] Body stream error: #{inspect(reason)}")
        :gen_statem.cast(pool, {:stream_body_error, request_ref, reason})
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
            # Call callback if present for streaming
            if request_state.callback do
              request_state.callback.({:data, data})
            end

            # Send activity notification to caller so it can reset timeout
            # This prevents timeout during active data transfer
            signal_activity(
              request_state.completion_callback,
              request_state.caller_ref,
              byte_size(data)
            )

            # Only accumulate data in responses if there's no callback
            # When callback is present, build_streaming_response_summary is used
            # which only needs bytes_received, not the actual data
            # This avoids O(n²) memory growth and list append for large responses
            if request_state.callback do
              %{
                request_state
                | bytes_received: request_state.bytes_received + byte_size(data)
              }
            else
              %{
                request_state
                | responses: request_state.responses ++ [{:data, data}],
                  bytes_received: request_state.bytes_received + byte_size(data)
              }
            end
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
