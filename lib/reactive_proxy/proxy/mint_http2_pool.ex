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

  alias ReactiveProxy.Proxy.ConnectionRecorder
  alias ReactiveProxy.Proxy.FlowControl.Config, as: FlowControlConfig
  alias ReactiveProxy.Proxy.ProtocolCache
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Proxy.TlsInfoExtractor
  alias ReactiveProxy.Settings.Defaults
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
    :registry_key,
    # Tenant ID (set from first request, used for outbound connection close stats)
    :tenant_id,
    # HTTP/2 per-stream flow control state
    # Design: Connection window acknowledged at threshold (batched for efficiency)
    #         Stream windows controlled per-stream based on client speed
    # See FlowControl.Config for configuration options
    flow_control: %{
      # Bytes received but not yet acknowledged at connection level
      pending_connection_ack: 0,
      # Total buffered bytes across all streams (for connection-level alarm)
      connection_buffer_size: 0,
      # True when buffer limit exceeded - additional safety limit
      connection_alarmed: false,
      # Per-stream flow control: %{ref => %{pending_ack: int, buffer_size: int, paused: bool}}
      streams: %{},
      # Tracks inbound window expansion. Connection and stream windows are handled
      # independently: the connection window uses a Mint-internal field (one-shot,
      # re-sending would accumulate), while stream windows use put_settings (safe to
      # retry). inbound_windows_expanded gates the fast-path early return; only set
      # true once both expansions have succeeded.
      inbound_connection_expanded: false,
      inbound_windows_expanded: false,
      # Monotonic timestamp (ms) before which we skip the expansion check when the
      # memory pressure tier is at the H2 default. Prevents reading persistent_term
      # on every {:data_sent} under high throughput on memory-constrained hosts.
      inbound_expansion_retry_after: 0,
      # Last-read value of effective_window_bytes(), cached so update_flow_control_buffers
      # (called on every incoming DATA frame) does not hit :persistent_term on the hot path.
      # Refreshed by maybe_expand_inbound_windows, which runs on the much-less-frequent
      # {:data_sent} events.
      cached_window_bytes: FlowControlConfig.get(:max_inbound_window_bytes)
    },
    # Pending body chunk senders - blocked callers waiting for WINDOW_UPDATE
    # %{request_ref => :queue.queue() of {from, chunk}}
    # When WINDOW_UPDATE is received, we process the queue and reply to callers
    pending_body_chunks: %{},
    # Outbound connection recording
    outbound_connection_id: nil,
    # Connection statistics
    request_count: 0,
    bytes_sent: 0,
    bytes_received: 0,
    # Count of active requests with a streaming callback (non-nil response_callback).
    # Used for O(1) check in flow control hot path instead of scanning all requests.
    streaming_request_count: 0
  ]

  # ETS table for capacity caching (shared with MintPoolHttpClient)
  @capacity_ets :mint_tenant_pool_registry

  # Health check interval for detecting stuck streams (10 seconds)
  @health_check_interval_ms 10_000
  # Warn if any stream has been open longer than this (15 seconds)
  @stuck_stream_threshold_us 15_000_000

  # Get default idle timeout from config with fallback
  defp default_idle_timeout_ms, do: Defaults.http2_idle_timeout_ms()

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
      start: {__MODULE__, :start_link, [opts]},
      # :temporary — pools are recreated on demand by ensure_http2_pool_exists,
      # so the supervisor should NOT auto-restart them (avoids counting toward max_restarts).
      restart: :temporary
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

    # persistent_term seeded by HttpProxyServer.init/1; falls back to Defaults in tests.
    call_timeout =
      Keyword.get(
        opts,
        :call_timeout_ms,
        :persistent_term.get(
          {__MODULE__, :http2_call_timeout_ms},
          Defaults.http2_call_timeout_ms()
        )
      )

    # Pre-check capacity via ETS (fast, non-blocking) before making call
    # This prevents calls from queueing behind :info messages when pool is busy
    # Use 80% threshold to reduce race conditions where many requests pass ETS
    # check but then get rejected by pool's actual capacity check
    case get_capacity_cached(pool) do
      {:ok, _open_streams, :infinity} ->
        # Server advertises unlimited concurrent streams - always has capacity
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
          caller_ref,
          call_timeout
        )

      {:ok, open_streams, max_streams}
      when is_integer(max_streams) and open_streams >= max_streams * 0.8 ->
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
          caller_ref,
          call_timeout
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
         caller_ref,
         call_timeout
       ) do
    :gen_statem.call(
      pool,
      {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
       completion_callback, caller_ref},
      call_timeout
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

  @doc """
  Returns capacity info for this connection.

  Returns `{:ok, %{open_streams: n, max_streams: m}}` if connected,
  or `{:error, :not_connected}` if disconnected.

  Use this to check if a connection has room before sending a request.
  """
  def get_capacity(pool) do
    :gen_statem.call(pool, :get_capacity, Defaults.http2_call_timeout_ms())
  catch
    :exit, _ -> {:error, :not_available}
  end

  @doc """
  Get diagnostic state for debugging stuck pools.
  Non-blocking: uses a short timeout and catches exits.
  Returns a map with pool internals or `{:error, reason}`.
  """
  @spec get_diagnostic_state(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def get_diagnostic_state(pool) do
    :gen_statem.call(pool, :get_diagnostic_state, 2_000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout_getting_diagnostics}
    :exit, {:noproc, _} -> {:error, :pool_dead}
    :exit, reason -> {:error, {:exit, reason}}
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

  # Build diagnostic state map for debugging stuck pools
  defp build_diagnostic_state(state, gen_statem_state) do
    now = System.monotonic_time(:microsecond)
    {:message_queue_len, mq_len} = Process.info(self(), :message_queue_len)
    fc = state.flow_control

    stream_details =
      Enum.map(state.requests, fn {ref, req} ->
        age_ms = div(now - (Map.get(req, :start_time) || now), 1000)
        stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, buffer_size: 0, paused: false})

        has_status? = Enum.any?(req.responses, &match?({:status, _}, &1))
        has_headers? = Enum.any?(req.responses, &match?({:headers, _}, &1))
        has_done? = Enum.any?(req.responses, &match?({:done, _}, &1))

        %{
          ref: inspect(ref),
          age_ms: age_ms,
          bytes_received: req.bytes_received,
          has_status: has_status?,
          has_headers: has_headers?,
          has_done: has_done?,
          response_count: length(req.responses),
          streaming_body: Map.get(req, :streaming_body, false),
          body_eof_sent: Map.get(req, :body_eof_sent, false),
          fc_pending_ack: stream_fc.pending_ack,
          fc_buffer_size: stream_fc.buffer_size,
          fc_paused: stream_fc.paused
        }
      end)

    %{
      pool_name: inspect(state.name),
      host: state.host,
      port: state.port,
      gen_statem_state: gen_statem_state,
      conn_open: state.conn != nil and Mint.HTTP.open?(state.conn),
      conn_writable: state.conn != nil and Mint.HTTP.open?(state.conn, :write),
      open_streams: map_size(state.requests),
      max_streams: state.max_streams,
      mailbox_len: mq_len,
      fc_pending_connection_ack: fc.pending_connection_ack,
      fc_connection_buffer_size: fc.connection_buffer_size,
      fc_connection_alarmed: fc.connection_alarmed,
      fc_cached_window_bytes: fc.cached_window_bytes,
      fc_inbound_windows_expanded: fc.inbound_windows_expanded,
      fc_stream_count: map_size(fc.streams),
      pending_body_chunks: map_size(state.pending_body_chunks),
      request_count: state.request_count,
      streams: stream_details
    }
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

  # Signal error to all pending requests. Used during connection close, state
  # transitions, and termination to prevent callers from hanging indefinitely.
  defp signal_error_to_pending_requests(requests, error, context) do
    count = map_size(requests)

    if count > 0 do
      Logger.warning("[HTTP/2 Pool] #{context} — signaling error to #{count} pending request(s)")

      Enum.each(requests, fn {_ref, request_state} ->
        signal_completion(request_state.completion_callback, request_state.caller_ref, error)
      end)
    end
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
  def terminate(reason, _state_name, state) do
    pending = map_size(state.requests)

    if pending > 0 do
      Logger.warning(
        "[HTTP/2 Pool] terminate reason=#{inspect(reason)} for #{state.host}:#{state.port} " <>
          "with #{pending} pending request(s)"
      )
    end

    # Signal error to any remaining pending requests so callers don't hang
    # waiting for a completion that will never arrive (e.g., pool crash or shutdown).
    signal_error_to_pending_requests(
      state.requests,
      {:error, %Mint.TransportError{reason: :closed}},
      "Pool terminating (#{inspect(reason)}) for #{state.host}:#{state.port}"
    )

    # Record outbound connection close with stats
    maybe_record_outbound_close(state.outbound_connection_id, reason, connection_stats(state))

    # Clean up ETS entries on termination
    remove_ets_capacity(state)

    # Clean up registry entry if we have a registry key
    if state.registry_key do
      :ets.delete(@capacity_ets, state.registry_key)

      Logger.info(
        "[HTTP/2 Pool] Terminated and cleaned up registry key=#{inspect(state.registry_key)} " <>
          "for #{state.host}:#{state.port}"
      )
    else
      Logger.warning(
        "[HTTP/2 Pool] Terminated WITHOUT registry_key for #{state.host}:#{state.port} " <>
          "(name=#{inspect(state.name)})"
      )
    end

    :ok
  end

  # State: disconnected - no connection established

  def disconnected(:enter, _old_state, state) do
    # Set idle timeout so disconnected pools self-terminate instead of leaking.
    # Without this, pools that lose their connection (e.g., mock server stopped)
    # would sit in disconnected state forever, accumulating over time.
    idle_action = [{:state_timeout, get_idle_timeout(state), :idle_check}]

    # Record outbound connection close when transitioning to disconnected
    if state.outbound_connection_id do
      maybe_record_outbound_close(
        state.outbound_connection_id,
        :disconnected,
        connection_stats(state)
      )

      {:keep_state,
       %{state | outbound_connection_id: nil, request_count: 0, bytes_sent: 0, bytes_received: 0},
       idle_action}
    else
      {:keep_state_and_data, idle_action}
    end
  end

  def disconnected(:state_timeout, :idle_check, state) do
    # Disconnected pool has been idle too long - stop to prevent pool leak
    Logger.debug(
      "[HTTP/2] Stopping idle disconnected pool for #{state.host}:#{state.port} " <>
        "after #{get_idle_timeout(state)}ms"
    )

    :telemetry.execute(
      [:reactive_proxy, :pool, :connection_closed],
      %{count: 1},
      %{host: state.host, port: state.port, reason: :idle_timeout_disconnected, protocol: :http2}
    )

    remove_ets_capacity(state)
    {:stop, :normal}
  end

  def disconnected(
        :cast,
        {:request, scheme, host, port, path, method, headers, body, tenant_id, response_callback,
         completion_callback, caller_ref},
        state
      ) do
    # Need to establish connection
    Logger.debug("[HTTP/2 Pool] DISCONNECTED CAST: #{host}:#{port}#{path} - will connect first")

    result = safe_establish_connection(scheme, host, port, tenant_id)

    case result do
      {:ok, conn, "HTTP/1.1", outbound_id} ->
        # Got HTTP/1.1 connection when we wanted HTTP/2
        # Close the connection and return error to trigger fallback
        maybe_record_outbound_close(outbound_id, :http1_fallback)
        Mint.HTTP.close(conn)
        Logger.debug("HTTP/2 pool got HTTP/1.1 connection, triggering fallback")

        signal_completion(
          completion_callback,
          caller_ref,
          {:error,
           %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}}
        )

        :keep_state_and_data

      {:ok, conn, protocol, outbound_id} ->
        # Connection established with HTTP/2, cache max_streams from server settings
        max_streams = get_max_streams(conn)

        new_state = %{
          state
          | conn: conn,
            scheme: scheme,
            host: host,
            port: port,
            protocol: protocol,
            max_streams: max_streams,
            outbound_connection_id: outbound_id,
            tenant_id: tenant_id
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
                requests: Map.put(new_state.requests, ref, request_state),
                streaming_request_count:
                  new_state.streaming_request_count + streaming_delta(response_callback)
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
                requests: Map.put(new_state.requests, ref, request_state),
                streaming_request_count:
                  new_state.streaming_request_count + streaming_delta(response_callback)
            }

            update_ets_capacity(new_state)

            # Spawn body streamer process
            pool = self()
            spawn_body_streamer(pool, ref, stream_fn)

            {:next_state, :connected, new_state}

          {:error, conn, reason} ->
            # Request failed
            Logger.error("Failed to make request: #{inspect(reason)}")
            maybe_record_outbound_close(outbound_id, :request_failed)
            Mint.HTTP.close(conn)
            signal_completion(completion_callback, caller_ref, {:error, reason})
            {:keep_state, %{state | conn: nil, outbound_connection_id: nil}}
        end

      {:error, reason} ->
        # Connection failed
        # For HTTP scheme (h2c), connection failures should trigger HTTP/1.1 fallback
        # For HTTPS, the error indicates a genuine connection failure
        fallback_error =
          if scheme == :http do
            Logger.debug(
              "[h2c] Connection failed for #{host}:#{port}, triggering HTTP/1.1 fallback: #{inspect(reason)}"
            )

            %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}
          else
            Logger.error("Failed to connect: #{inspect(reason)}")
            reason
          end

        signal_completion(completion_callback, caller_ref, {:error, fallback_error})
        :keep_state_and_data
    end
  end

  def disconnected({:call, from}, :get_diagnostic_state, state) do
    diag = build_diagnostic_state(state, :disconnected)
    {:keep_state_and_data, [{:reply, from, {:ok, diag}}]}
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

    result = safe_establish_connection(scheme, host, port, tenant_id)

    case result do
      {:ok, conn, "HTTP/1.1", outbound_id} ->
        # Got HTTP/1.1 connection when we wanted HTTP/2
        maybe_record_outbound_close(outbound_id, :http1_fallback)
        Mint.HTTP.close(conn)
        Logger.debug("HTTP/2 pool got HTTP/1.1 connection, triggering fallback")

        {:keep_state_and_data,
         [
           {:reply, from,
            {:error,
             %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}}}
         ]}

      {:ok, conn, protocol, outbound_id} ->
        # Connection established with HTTP/2, cache max_streams from server settings
        max_streams = get_max_streams(conn)

        new_state = %{
          state
          | conn: conn,
            scheme: scheme,
            host: host,
            port: port,
            protocol: protocol,
            max_streams: max_streams,
            outbound_connection_id: outbound_id,
            tenant_id: tenant_id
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
                requests: Map.put(new_state.requests, ref, request_state),
                streaming_request_count:
                  new_state.streaming_request_count + streaming_delta(response_callback)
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
                requests: Map.put(new_state.requests, ref, request_state),
                streaming_request_count:
                  new_state.streaming_request_count + streaming_delta(response_callback)
            }

            update_ets_capacity(new_state)

            # Spawn body streamer process
            pool = self()
            spawn_body_streamer(pool, ref, stream_fn)

            {:next_state, :connected, new_state, [{:reply, from, {:ok, caller_ref}}]}

          {:error, conn, reason} ->
            # Request failed
            Logger.error("Failed to make request: #{inspect(reason)}")
            maybe_record_outbound_close(outbound_id, :request_failed)
            Mint.HTTP.close(conn)

            {:keep_state, %{state | conn: nil, outbound_connection_id: nil},
             [{:reply, from, {:error, reason}}]}
        end

      {:error, reason} ->
        # Connection failed
        # For HTTP scheme (h2c), connection failures should trigger HTTP/1.1 fallback
        # For HTTPS, the error indicates a genuine connection failure
        fallback_error =
          if scheme == :http do
            Logger.debug(
              "[h2c] Connection failed for #{host}:#{port}, triggering HTTP/1.1 fallback: #{inspect(reason)}"
            )

            %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}
          else
            Logger.error("Failed to connect: #{inspect(reason)}")
            reason
          end

        {:keep_state_and_data, [{:reply, from, {:error, fallback_error}}]}
    end
  end

  def disconnected(:info, _msg, _state) do
    :keep_state_and_data
  end

  # Handle body chunk calls when disconnected - pool may have disconnected during streaming
  def disconnected({:call, from}, {:stream_body_chunk, _request_ref, _chunk}, _state) do
    {:keep_state_and_data, [{:reply, from, {:error, :not_connected}}]}
  end

  # Handle body EOF/error casts when disconnected - just ignore
  def disconnected(:cast, {:stream_body_eof, _request_ref}, _state) do
    :keep_state_and_data
  end

  def disconnected(:cast, {:stream_body_error, _request_ref, _reason}, _state) do
    :keep_state_and_data
  end

  # State: connected - connection established and active

  def connected(:enter, _old_state, state) do
    # Named event timeout — same name cancels/restarts any existing timer
    # on re-entry to :connected. Not cancelled automatically on state exit;
    # handled explicitly in connected_read_only.
    health_check_action = {{:timeout, :health_check}, @health_check_interval_ms, :health_check}

    # Set idle timeout if no pending requests
    if map_size(state.requests) == 0 do
      {:keep_state_and_data,
       [health_check_action, {:state_timeout, get_idle_timeout(state), :idle_check}]}
    else
      # Cancel any existing idle timeout when we have active requests
      {:keep_state_and_data, [health_check_action, {:state_timeout, :infinity, nil}]}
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
    state = validate_connection_state(state)

    request_params =
      {scheme, host, port, path, method, headers, body, tenant_id, response_callback,
       completion_callback, caller_ref}

    case validate_request_preconditions(state, scheme, host, port, from) do
      {:ok, :proceed} ->
        handle_call_request(from, request_params, state)

      result ->
        result
    end
  end

  def connected({:call, from}, :get_diagnostic_state, state) do
    diag = build_diagnostic_state(state, :connected)
    {:keep_state, state, [{:reply, from, {:ok, diag}}]}
  end

  def connected({:call, from}, :get_capacity, state) do
    # Validate connection state before reporting capacity
    state = validate_connection_state(state)

    if state.conn && Mint.HTTP.open?(state.conn) do
      open_streams = Mint.HTTP2.open_request_count(state.conn)

      max_streams = get_max_streams(state.conn)

      {:keep_state, state,
       [{:reply, from, {:ok, %{open_streams: open_streams, max_streams: max_streams}}}]}
    else
      # Connection was closed — signal errors inline and zero requests, since terminate/3
      # should not re-signal callers that were already notified here.
      signal_error_to_pending_requests(
        state.requests,
        {:error, %Mint.TransportError{reason: :closed}},
        "get_capacity found closed connection for #{state.host}:#{state.port}"
      )

      {:stop_and_reply, :normal, [{:reply, from, {:error, :not_connected}}],
       %{state | conn: nil, requests: %{}, streaming_request_count: 0}}
    end
  end

  # Handle streaming body chunk from body streamer process (synchronous with backpressure)
  # When window is exhausted, the caller is queued and will be replied to when WINDOW_UPDATE arrives.
  # Chunks larger than the flow control window are split: the portion that fits is sent immediately,
  # and the remainder is queued. This prevents deadlocks where an oversized chunk can never be sent
  # because it always exceeds the window, even after WINDOW_UPDATE.
  def connected({:call, from}, {:stream_body_chunk, request_ref, chunk}, state) do
    case Map.get(state.requests, request_ref) do
      nil ->
        # Request already completed or errored
        {:keep_state_and_data, [{:reply, from, {:error, :request_gone}}]}

      _request_state ->
        # Check if there are pending chunks for this request - must queue to maintain order
        case Map.get(state.pending_body_chunks, request_ref) do
          nil ->
            # No pending chunks, try to send directly
            send_body_chunk_with_splitting(state, request_ref, from, chunk)

          queue ->
            # Already have pending chunks, must queue to maintain order
            new_queue = :queue.in({from, chunk}, queue)
            new_pending = Map.put(state.pending_body_chunks, request_ref, new_queue)
            {:keep_state, %{state | pending_body_chunks: new_pending}}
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

      request_state ->
        # Send end-of-body signal to upstream
        case Mint.HTTP.stream_request_body(state.conn, request_ref, :eof) do
          {:ok, conn} ->
            Logger.debug("[HTTP/2 Pool] Body streaming complete for request")

            # Mark that body EOF was sent - critical for proper request cleanup
            updated_request_state = Map.put(request_state, :body_eof_sent, true)
            updated_requests = Map.put(state.requests, request_ref, updated_request_state)

            {:keep_state, %{state | conn: conn, requests: updated_requests}}

          {:error, conn, reason} ->
            Logger.error("[HTTP/2 Pool] Failed to send body EOF: #{inspect(reason)}")
            {:keep_state, %{state | conn: conn}}
        end
    end
  end

  # Handle streaming body EOF with trailing headers
  def connected(:cast, {:stream_body_eof_with_trailers, request_ref, trailers}, state) do
    case Map.get(state.requests, request_ref) do
      nil ->
        Logger.debug("[HTTP/2 Pool] Ignoring body EOF with trailers for unknown request")
        :keep_state_and_data

      request_state ->
        case Mint.HTTP.stream_request_body(state.conn, request_ref, {:eof, trailers}) do
          {:ok, conn} ->
            Logger.debug("[HTTP/2 Pool] Body streaming with trailers complete for request")
            updated_request_state = Map.put(request_state, :body_eof_sent, true)
            updated_requests = Map.put(state.requests, request_ref, updated_request_state)
            {:keep_state, %{state | conn: conn, requests: updated_requests}}

          {:error, conn, reason} ->
            Logger.error(
              "[HTTP/2 Pool] Failed to send body EOF with trailers: #{inspect(reason)}"
            )

            {:keep_state, %{state | conn: conn}}
        end
    end
  end

  # Handle streaming body error
  def connected(:cast, {:stream_body_error, request_ref, reason}, state) do
    case Map.get(state.requests, request_ref) do
      nil ->
        # Request already completed - ignore, but still clean up pending chunks
        new_state = cleanup_pending_body_chunks(state, request_ref)
        {:keep_state, new_state}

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

        # Clean up both the request and any pending body chunks
        dec = if streaming_request?(state, request_ref), do: 1, else: 0

        new_state = %{
          state
          | conn: new_conn,
            requests: Map.delete(state.requests, request_ref),
            streaming_request_count: max(0, state.streaming_request_count - dec)
        }

        new_state = cleanup_pending_body_chunks(new_state, request_ref)

        update_ets_capacity(new_state)
        {:keep_state, new_state}
    end
  end

  # Handle backpressure signal from H2StreamWriter - pause flow control
  def connected(:info, {:stream_backpressure, _conn_id, ref, :pause}, state) do
    fc = state.flow_control
    stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, buffer_size: 0, paused: false})

    updated_stream_fc = %{stream_fc | paused: true}
    updated_fc = %{fc | streams: Map.put(fc.streams, ref, updated_stream_fc)}

    :telemetry.execute(
      [:reactive_proxy, :flow_control, :backpressure],
      %{pending_ack: stream_fc.pending_ack, buffer_size: stream_fc.buffer_size},
      %{signal: :pause, host: state.host, port: state.port}
    )

    Logger.debug("[HTTP/2 Pool] Backpressure pause for stream ref=#{inspect(ref)}")
    {:keep_state, %{state | flow_control: updated_fc}}
  end

  # Handle backpressure signal from H2StreamWriter - resume flow control
  def connected(:info, {:stream_backpressure, _conn_id, ref, :resume}, state) do
    fc = state.flow_control
    stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, buffer_size: 0, paused: true})

    updated_stream_fc = %{stream_fc | paused: false}
    updated_fc = %{fc | streams: Map.put(fc.streams, ref, updated_stream_fc)}
    new_state = %{state | flow_control: updated_fc}

    :telemetry.execute(
      [:reactive_proxy, :flow_control, :backpressure],
      %{pending_ack: stream_fc.pending_ack, buffer_size: stream_fc.buffer_size},
      %{signal: :resume, host: state.host, port: state.port}
    )

    Logger.debug("[HTTP/2 Pool] Backpressure resume for stream ref=#{inspect(ref)}")

    # Acknowledge any pending stream data now that writer is ready
    if stream_fc.pending_ack > 0 do
      {:keep_state, do_acknowledge_stream_data(new_state, ref)}
    else
      {:keep_state, new_state}
    end
  end

  # Handle data sent confirmation from H2StreamWriter
  # This allows accurate buffer tracking - decrement when data is actually written to client socket
  def connected(:info, {:data_sent, _conn_id, ref, bytes_sent}, state) do
    fc = state.flow_control
    stream_fc = Map.get(fc.streams, ref)

    if stream_fc do
      # Decrement stream buffer
      new_stream_buffer = max(0, stream_fc.buffer_size - bytes_sent)
      updated_stream_fc = %{stream_fc | buffer_size: new_stream_buffer}

      # Decrement connection buffer
      new_conn_buffer = max(0, fc.connection_buffer_size - bytes_sent)

      # Log if alarmed to track recovery
      if fc.connection_alarmed do
        Logger.warning(
          "[HTTP/2 Pool] Buffer draining: #{fc.connection_buffer_size} -> #{new_conn_buffer} bytes (sent #{bytes_sent})"
        )
      end

      updated_fc = %{
        fc
        | connection_buffer_size: new_conn_buffer,
          streams: Map.put(fc.streams, ref, updated_stream_fc)
      }

      state = %{state | flow_control: updated_fc}

      # Check if buffer alarm should be cleared
      state = check_buffer_alarm(state)

      # Grow inbound receive windows once data is confirmed flowing to client.
      # Deferred from connect time so only connections with real traffic are expanded.
      state = maybe_expand_inbound_windows(state)

      # After buffer drains, re-check if pending WINDOW_UPDATEs should be sent.
      # Without this, a deadlock occurs: when connection_buffer_size exceeded
      # cached_window_bytes, the pool stopped acknowledging to upstream. The buffer
      # drains here via {:data_sent}, but update_flow_control_buffers (which does the
      # acknowledge) is only called on incoming DATA — which can't arrive because
      # upstream is waiting for our WINDOW_UPDATE. Flush pending acks now.
      # force: true bypasses the 160KB batching threshold — any pending ack must be
      # sent immediately here or upstream stalls for payloads between 65KB and 160KB.
      state = maybe_flush_pending_connection_ack(state, true)

      {:keep_state, state}
    else
      # Stream already cleaned up, ignore
      {:keep_state, state}
    end
  end

  def connected({:timeout, :health_check}, :health_check, state) do
    now = System.monotonic_time(:microsecond)
    pending_count = map_size(state.requests)
    # Named event timeout — the same name cancels any existing timer on re-entry
    # to :connected. Named timeouts are NOT auto-cancelled on state exit; the timer
    # persists into connected_read_only where it fires once without rescheduling.
    reschedule = {{:timeout, :health_check}, @health_check_interval_ms, :health_check}

    if pending_count > 0 do
      log_health_check_status(state, now, pending_count)
    end

    {:keep_state, state, [reschedule]}
  end

  def connected(:info, message, state) do
    case Mint.HTTP.stream(state.conn, message) do
      {:ok, conn, responses} ->
        handle_successful_stream(%{state | conn: conn}, responses)

      {:error, conn, reason, responses} ->
        Logger.warning(
          "[HTTP/2 Pool] Stream error: #{inspect(reason)} for #{state.host}:#{state.port}"
        )

        handle_stream_error(state, conn, reason, responses)

      :unknown ->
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

    maybe_record_outbound_close(
      state.outbound_connection_id,
      :idle_timeout,
      connection_stats(state)
    )

    if state.conn, do: Mint.HTTP.close(state.conn)
    remove_ets_capacity(state)

    # Stop the pool process entirely - it will be recreated on next request
    # This ensures clean registry state and avoids zombie disconnected pools
    # Note: outbound close already recorded above, terminate won't double-record
    {:stop, :normal, %{state | outbound_connection_id: nil}}
  end

  defp handle_successful_stream(state, responses) do
    {state, actions} = handle_responses_with_state_check(state, responses)
    emit_window_update_telemetry(state, responses)
    {state, flush_actions} = maybe_flush_pending_chunks(state, responses)
    determine_connection_state(state, actions ++ flush_actions)
  end

  defp emit_window_update_telemetry(state, responses) do
    responses
    |> Enum.filter(&match?({:window_update, _, _}, &1))
    |> Enum.each(fn {:window_update, type, increment} ->
      :telemetry.execute(
        [:reactive_proxy, :flow_control, :window_update_received],
        %{increment: increment},
        %{
          type: type,
          host: state.host,
          port: state.port,
          pending_chunks: map_size(state.pending_body_chunks)
        }
      )
    end)
  end

  defp maybe_flush_pending_chunks(state, _responses) do
    # Always attempt to flush pending body chunks on any incoming message.
    # Mint HTTP/2 processes WINDOW_UPDATE frames silently (updates internal window
    # size without adding to the responses list), so we cannot detect them from
    # responses. Instead, we attempt to flush on every TCP message - if the window
    # is still exhausted, flush_request_body_queue returns chunks to the queue.
    if map_size(state.pending_body_chunks) > 0 do
      Logger.debug("[HTTP/2 Pool] Attempting to flush pending body chunks after incoming message")
      flush_pending_body_chunks(state)
    else
      {state, []}
    end
  end

  defp determine_connection_state(state, actions) do
    cond do
      Mint.HTTP.open?(state.conn, :write) ->
        idle_action =
          if map_size(state.requests) == 0 do
            [{:state_timeout, get_idle_timeout(state), :idle_check}]
          else
            [{:state_timeout, :infinity, nil}]
          end

        {:keep_state, state, actions ++ idle_action}

      Mint.HTTP.open?(state.conn, :read) and map_size(state.requests) > 0 ->
        {:next_state, :connected_read_only, state, actions}

      true ->
        # Connection fully closed — signal error to any remaining pending requests
        # so callers don't hang waiting for a completion that will never arrive.
        signal_error_to_pending_requests(
          state.requests,
          {:error, %Mint.TransportError{reason: :closed}},
          "Connection fully closed for #{state.host}:#{state.port}"
        )

        if state.conn, do: Mint.HTTP.close(state.conn)
        remove_ets_capacity(state)

        # Stop immediately instead of lingering in :disconnected state.
        # A lingering disconnected pool stays in the ETS registry with no capacity,
        # causing pool_capacity_ratio to return {:alive, 0.0} — which looks like the
        # "best" (least loaded) pool, routing new requests to a dead connection.
        # Stopping triggers terminate/3 which cleans up the registry key.
        # New pools are created on-demand by ensure_http2_pool_exists.
        {:stop, :normal, %{state | conn: nil, requests: %{}, streaming_request_count: 0}}
    end
  end

  defp handle_stream_error(state, conn, reason, responses) do
    new_state = %{state | conn: conn} |> handle_responses_state(responses)

    :telemetry.execute(
      [:reactive_proxy, :pool, :connection_closed],
      %{count: 1},
      %{host: state.host, port: state.port, reason: :error, error: reason, protocol: :http2}
    )

    Logger.error("Connection error: #{inspect(reason)}")
    Mint.HTTP.close(conn)

    # For h2c (HTTP/2 cleartext), convert connection errors to trigger HTTP/1.1 fallback
    fallback_error =
      if state.scheme == :http do
        Logger.debug(
          "[h2c] Connection closed for #{state.host}:#{state.port}, triggering HTTP/1.1 fallback: #{inspect(reason)}"
        )

        %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}
      else
        reason
      end

    Enum.each(new_state.requests, fn {_ref, request_state} ->
      signal_completion(
        request_state.completion_callback,
        request_state.caller_ref,
        {:error, fallback_error}
      )
    end)

    remove_ets_capacity(new_state)
    {:stop, :normal, %{new_state | conn: nil, requests: %{}, streaming_request_count: 0}}
  end

  defp validate_request_preconditions(state, scheme, host, port, from) do
    cond do
      not host_matches?(state, scheme, host, port) ->
        Logger.warning("[HTTP/2 Pool] Request rejected: host mismatch for #{host}:#{port}")
        {:keep_state, state, [{:reply, from, {:error, :host_mismatch}}]}

      not connection_open?(state) ->
        Logger.warning("[HTTP/2 Pool] Connection closed, stopping pool for #{host}:#{port}")
        # Pass unmodified state (including requests) — terminate/3 iterates state.requests
        # and signals errors to all pending callers. Do NOT zero requests here or terminate
        # will have nothing to clean up and callers will hang.
        {:stop_and_reply, :normal, [{:reply, from, {:error, :not_connected}}], state}

      state.protocol == "HTTP/1.1" ->
        Logger.warning("[HTTP/2 Pool] Request rejected: HTTP/1.1 fallback for #{host}:#{port}")

        {:keep_state, state,
         [
           {:reply, from,
            {:error,
             %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}}}
         ]}

      true ->
        {:ok, :proceed}
    end
  end

  defp handle_call_request(
         from,
         {_scheme, _host, _port, path, method, headers, body, tenant_id, response_callback,
          completion_callback, caller_ref},
         state
       ) do
    pending_count = map_size(state.requests)

    # state.max_streams should be :infinity or integer after connection
    # Fallback only used if max_streams somehow not set (shouldn't happen)
    max_streams = state.max_streams || state.max_concurrent_streams_fallback

    # Check if we've hit the concurrent streams limit
    # Note: If max_streams is :infinity, the comparison will always be false (correct behavior)
    at_capacity? =
      case max_streams do
        :infinity -> false
        n when is_integer(n) -> pending_count >= n
      end

    if at_capacity? do
      {:keep_state, state,
       [
         {:reply, from,
          {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests, module: Mint.HTTP2}}}
       ]}
    else
      handle_make_request(
        from,
        state,
        {path, method, headers, body, tenant_id, response_callback, completion_callback,
         caller_ref}
      )
    end
  end

  defp handle_make_request(
         from,
         state,
         {path, method, headers, body, tenant_id, response_callback, completion_callback,
          caller_ref}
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

        # Cancel idle timer — pool now has an active request
        {:keep_state, new_state,
         [{:reply, from, {:ok, caller_ref}}, {:state_timeout, :infinity, nil}]}

      {:ok_streaming, conn, ref, stream_fn} ->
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

        pool = self()
        spawn_body_streamer(pool, ref, stream_fn)

        # Cancel idle timer — pool now has an active request
        {:keep_state, new_state,
         [{:reply, from, {:ok, caller_ref}}, {:state_timeout, :infinity, nil}]}

      {:error, conn, %Mint.HTTPError{reason: :too_many_concurrent_requests} = reason} ->
        {:keep_state, %{state | conn: conn}, [{:reply, from, {:error, reason}}]}

      {:error, conn, reason} ->
        Logger.error("Request failed: #{inspect(reason)}")
        Mint.HTTP.close(conn)

        {:stop_and_reply, :normal, [{:reply, from, {:error, reason}}], %{state | conn: nil}}
    end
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

  def connected_read_only({:call, from}, :get_diagnostic_state, state) do
    diag = build_diagnostic_state(state, :connected_read_only)
    {:keep_state, state, [{:reply, from, {:ok, diag}}]}
  end

  def connected_read_only({:call, from}, :get_capacity, _state) do
    {:keep_state_and_data, [{:reply, from, {:error, :read_only}}]}
  end

  # Handle body chunk calls in read-only mode - reject with error
  def connected_read_only({:call, from}, {:stream_body_chunk, _request_ref, _chunk}, _state) do
    {:keep_state_and_data, [{:reply, from, {:error, :read_only}}]}
  end

  # Handle body EOF/error casts in read-only mode - ignore
  def connected_read_only(:cast, {:stream_body_eof, _request_ref}, _state) do
    :keep_state_and_data
  end

  def connected_read_only(:cast, {:stream_body_error, _request_ref, _reason}, _state) do
    :keep_state_and_data
  end

  # Handle backpressure signals in read-only mode (draining)
  def connected_read_only(:info, {:stream_backpressure, _conn_id, ref, :pause}, state) do
    fc = state.flow_control
    stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, buffer_size: 0, paused: false})
    updated_stream_fc = %{stream_fc | paused: true}
    updated_fc = %{fc | streams: Map.put(fc.streams, ref, updated_stream_fc)}
    {:keep_state, %{state | flow_control: updated_fc}}
  end

  def connected_read_only(:info, {:stream_backpressure, _conn_id, ref, :resume}, state) do
    fc = state.flow_control
    stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, buffer_size: 0, paused: true})
    updated_stream_fc = %{stream_fc | paused: false}
    updated_fc = %{fc | streams: Map.put(fc.streams, ref, updated_stream_fc)}
    new_state = %{state | flow_control: updated_fc}

    if stream_fc.pending_ack > 0 do
      {:keep_state, do_acknowledge_stream_data(new_state, ref)}
    else
      {:keep_state, new_state}
    end
  end

  # Handle health check timer that persists from :connected state.
  # Named event timeouts are NOT auto-cancelled on state exit.
  # Reschedule while draining so slow connections are still monitored.
  def connected_read_only({:timeout, :health_check}, :health_check, state) do
    pending = map_size(state.requests)

    if pending > 0 do
      Logger.warning(
        "[HTTP/2 Pool Health] #{state.host}:#{state.port} READ_ONLY: draining #{pending} streams"
      )

      {:keep_state_and_data,
       [{{:timeout, :health_check}, @health_check_interval_ms, :health_check}]}
    else
      :keep_state_and_data
    end
  end

  def connected_read_only(:info, {:data_sent, _conn_id, ref, bytes_sent}, state) do
    fc = state.flow_control
    stream_fc = Map.get(fc.streams, ref)

    if stream_fc do
      new_stream_buffer = max(0, stream_fc.buffer_size - bytes_sent)
      updated_stream_fc = %{stream_fc | buffer_size: new_stream_buffer}
      new_conn_buffer = max(0, fc.connection_buffer_size - bytes_sent)

      updated_fc = %{
        fc
        | connection_buffer_size: new_conn_buffer,
          streams: Map.put(fc.streams, ref, updated_stream_fc)
      }

      state = %{state | flow_control: updated_fc}
      state = check_buffer_alarm(state)
      state = maybe_flush_pending_connection_ack(state)
      {:keep_state, state}
    else
      {:keep_state, state}
    end
  end

  def connected_read_only(:info, message, state) do
    case Mint.HTTP.stream(state.conn, message) do
      {:ok, conn, responses} ->
        new_state = %{state | conn: conn}
        {final_state, _actions} = handle_responses_with_state_check(new_state, responses)

        # Check if we're done draining
        if map_size(final_state.requests) == 0 or not Mint.HTTP.open?(conn, :read) do
          # Signal error to any remaining pending requests before transitioning
          # so callers don't hang waiting for a completion that will never arrive.
          signal_error_to_pending_requests(
            final_state.requests,
            {:error, %Mint.TransportError{reason: :closed}},
            "Read-only connection closed for #{state.host}:#{state.port}"
          )

          Logger.debug("[HTTP/2] Finished draining connection to #{state.host}:#{state.port}")
          if final_state.conn, do: Mint.HTTP.close(final_state.conn)
          remove_ets_capacity(final_state)
          {:stop, :normal, %{final_state | conn: nil, requests: %{}, streaming_request_count: 0}}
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
        {:stop, :normal, %{new_state | conn: nil, requests: %{}, streaming_request_count: 0}}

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

        # CRITICAL: Must use handle_responses_with_state_check (not handle_responses_state)
        # to detect completed streams and signal their callers. Previously, responses
        # (including :done) were stored in request_state.responses but completion detection
        # never ran, causing streams to be stuck forever with complete responses.
        # This is the root cause of stuck streams under load: a :call for a new request
        # arrives and validate_connection_state steals the socket message from the mailbox
        # before gen_statem's :info handler can process it.
        {new_state, _actions} = handle_responses_with_state_check(new_state, responses)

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

          # Signal error to pending requests so callers don't hang
          signal_error_to_pending_requests(
            new_state.requests,
            {:error, %Mint.TransportError{reason: :closed}},
            "Connection closed during validation for #{state.host}:#{state.port}"
          )

          Mint.HTTP.close(conn)
          remove_ets_capacity(new_state)
          %{new_state | conn: nil, requests: %{}, streaming_request_count: 0}
        end

      {:error, conn, reason, responses} ->
        new_state = %{state | conn: conn}
        {new_state, _actions} = handle_responses_with_state_check(new_state, responses)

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

        # Signal error to pending requests BEFORE clearing them so callers
        # don't hang waiting for a completion that will never arrive.
        signal_error_to_pending_requests(
          new_state.requests,
          {:error, %Mint.TransportError{reason: :closed}},
          "Connection error during validation for #{state.host}:#{state.port}"
        )

        Mint.HTTP.close(conn)
        remove_ets_capacity(new_state)
        %{new_state | conn: nil, requests: %{}, streaming_request_count: 0}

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
      "[HTTP/2 Pool] Connection closed, stopping pool for #{state.host}:#{state.port}"
    )

    # Emit telemetry for connection closed (likely idle timeout from server)
    :telemetry.execute(
      [:reactive_proxy, :pool, :connection_closed],
      %{count: 1},
      %{host: state.host, port: state.port, reason: :idle_or_remote_close, protocol: :http2}
    )

    if state.conn, do: Mint.HTTP.close(state.conn)

    # Signal error to any existing pending requests so callers don't hang
    signal_error_to_pending_requests(
      state.requests,
      {:error, %Mint.TransportError{reason: :closed}},
      "Connection closed for #{state.host}:#{state.port}"
    )

    new_state = %{state | conn: nil, requests: %{}, streaming_request_count: 0}

    # Signal error to the new caller - they will retry with another pool or create a new one
    signal_completion(completion_callback, caller_ref, {:error, :not_connected})

    # Stop immediately - dead pools linger in ETS registry and get selected as "best" pool
    {:stop, :normal, new_state}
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
        last_used_at: System.monotonic_time(),
        streaming_request_count:
          state.streaming_request_count + streaming_delta(response_callback)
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
      {:ok, new_conn, protocol, outbound_id} ->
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
                last_used_at: System.monotonic_time(),
                outbound_connection_id: outbound_id,
                tenant_id: tenant_id,
                streaming_request_count: streaming_delta(response_callback)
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
                last_used_at: System.monotonic_time(),
                outbound_connection_id: outbound_id,
                tenant_id: tenant_id,
                streaming_request_count: streaming_delta(response_callback)
            }

            # Spawn body streamer process
            pool = self()
            spawn_body_streamer(pool, ref, stream_fn)

            {:keep_state, new_state}

          {:error, _, reason} ->
            maybe_record_outbound_close(outbound_id, :request_failed)
            Mint.HTTP.close(new_conn)
            signal_completion(completion_callback, caller_ref, {:error, reason})
            {:stop, :normal, %{state | conn: nil, outbound_connection_id: nil}}
        end

      {:error, reason} ->
        # For HTTP scheme (h2c), connection failures should trigger HTTP/1.1 fallback
        # For HTTPS, the error indicates a genuine connection failure
        fallback_error =
          if scheme == :http do
            Logger.debug(
              "[h2c] Connection failed for #{host}:#{port}, triggering HTTP/1.1 fallback: #{inspect(reason)}"
            )

            %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}, module: Mint.HTTP2}
          else
            reason
          end

        signal_completion(completion_callback, caller_ref, {:error, fallback_error})
        {:stop, :normal, %{state | conn: nil}}
    end
  end

  # Private functions

  # RFC 7540: If server doesn't send MAX_CONCURRENT_STREAMS, there is no limit (nil → :infinity)
  defp get_max_streams(conn) do
    case Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams) do
      nil -> :infinity
      value when is_integer(value) -> value
    end
  end

  # Wraps establish_connection/4 catching all Erlang exits (e.g. function_clause
  # for invalid ports, badarg, etc.) so pool GenServer state machine survives
  # bad inputs. The original exit reason is preserved in the TransportError so
  # callers/logs can distinguish this from a real closed connection.
  defp safe_establish_connection(scheme, host, port, tenant_id) do
    establish_connection(scheme, host, port, tenant_id)
  catch
    :exit, reason ->
      Logger.error("[HTTP/2 Pool] Connection exit for #{host}:#{port}: #{inspect(reason)}")

      {:error, %Mint.TransportError{reason: {:exit, reason}}}
  end

  defp establish_connection(scheme, host, port, tenant_id) do
    start_time = System.monotonic_time(:microsecond)

    # For plain HTTP, use h2c (HTTP/2 cleartext) with prior knowledge mode
    # For HTTPS, use ALPN negotiation
    result =
      if scheme == :http do
        establish_h2c_connection(host, port, start_time)
      else
        establish_https_connection(host, port, tenant_id, start_time)
      end

    # Record outbound connection on success
    case result do
      {:ok, conn, protocol} ->
        duration = System.monotonic_time(:microsecond) - start_time

        outbound_id =
          record_outbound_open(conn, scheme, host, port, tenant_id, protocol, duration)

        {:ok, conn, protocol, outbound_id}

      {:error, _reason} = error ->
        error
    end
  end

  # h2c (HTTP/2 cleartext) connection using prior knowledge mode
  # This connects directly with HTTP/2 over plain TCP without TLS
  defp establish_h2c_connection(host, port, start_time) do
    conn_opts = [
      mode: :active,
      # Enable manual flow control for HTTP/2
      auto_window_update: false,
      notify_window_update: true,
      # No transport opts needed for plain TCP
      transport_opts: []
    ]

    Logger.debug("[h2c] Connecting to #{host}:#{port} with HTTP/2 prior knowledge")

    case Mint.HTTP2.connect(:http, host, port, conn_opts) do
      {:ok, conn} ->
        duration = System.monotonic_time(:microsecond) - start_time
        protocol = "HTTP/2"

        # Drain pending messages with a timeout to detect immediate h2c rejections.
        # HTTP/1.1-only servers (e.g. Bandit with http_2_options: [enabled: false]) close
        # the connection within a few ms of receiving the H2 client preface.
        # Using after 0 misses this close, causing the body streamer to be spawned and
        # consume bytes from the inbound socket before the error is detected. When the
        # HTTP/1.1 fallback then reuses the body stream function, it gets a truncated body
        # (missing the bytes already consumed), causing Content-Length mismatches and 504s.
        # Waiting up to 100ms catches local rejections before any body streaming starts.
        case drain_h2c_initial_messages(conn) do
          {:ok, conn} ->
            # Log server's max_concurrent_streams
            server_max_streams = Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams)

            # Emit connect telemetry
            :telemetry.execute(
              [:reactive_proxy, :pool, :connect],
              %{duration: duration},
              %{host: host, port: port, protocol: protocol, scheme: :http, h2c: true}
            )

            Logger.debug(
              "[h2c] Connected to #{host}:#{port} via HTTP/2 cleartext, max_concurrent_streams: #{server_max_streams || "not set"}"
            )

            {:ok, conn, protocol}

          {:error, reason} ->
            duration = System.monotonic_time(:microsecond) - start_time

            :telemetry.execute(
              [:reactive_proxy, :pool, :connect],
              %{duration: duration},
              %{host: host, port: port, protocol: nil, scheme: :http, h2c: true, error: true}
            )

            Logger.debug(
              "[h2c] Server at #{host}:#{port} rejected h2c immediately (HTTP/1.1-only?): #{inspect(reason)}"
            )

            {:error, reason}
        end

      {:error, reason} ->
        duration = System.monotonic_time(:microsecond) - start_time

        # Emit connect telemetry for failures
        :telemetry.execute(
          [:reactive_proxy, :pool, :connect],
          %{duration: duration},
          %{host: host, port: port, protocol: nil, scheme: :http, h2c: true, error: true}
        )

        Logger.warning("[h2c] Failed to connect to #{host}:#{port}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # HTTPS connection with ALPN negotiation for HTTP/2
  defp establish_https_connection(host, port, tenant_id, start_time) do
    t_opts = transport_opts(:https, tenant_id, host)

    case t_opts do
      {:error, reason} ->
        Logger.error(
          "HTTP/2 pool connection aborted for https://#{host}:#{port}: #{inspect(reason)}"
        )

        {:error, reason}

      {:ok, opts} ->
        do_establish_https_connection(host, port, tenant_id, opts, start_time)
    end
  end

  defp do_establish_https_connection(host, port, tenant_id, t_opts, start_time) do
    conn_opts = [
      mode: :active,
      # Try HTTP/2 with fallback to HTTP/1.1
      protocols: [:http2, :http1],
      # Enable manual flow control for HTTP/2 (Cowboy-inspired)
      # Manual flow control using forked Mint with auto_window_update: false
      # Proven to be ~24% faster for large files and ~2x faster at high concurrency
      # We send WINDOW_UPDATE via acknowledge_data when threshold is reached (32KB)
      auto_window_update: false,
      # Notify us when server sends WINDOW_UPDATE (for outbound flow control)
      # This allows us to flush pending body chunks only when window actually opens
      notify_window_update: true,
      transport_opts: t_opts
    ]

    case Mint.HTTP.connect(:https, host, port, conn_opts) do
      {:ok, conn} ->
        duration = System.monotonic_time(:microsecond) - start_time

        # Detect the negotiated protocol
        protocol =
          case Mint.HTTP.protocol(conn) do
            :http2 -> "HTTP/2"
            :http1 -> "HTTP/1.1"
            _ -> "HTTP/1.1"
          end

        # Write the negotiated protocol back to the cache so future requests skip
        # the optimistic :http2 guess and go directly to the right protocol pool.
        protocol_atom = if protocol == "HTTP/2", do: :http2, else: :http1
        ProtocolCache.store_protocol(tenant_id, :https, host, port, protocol_atom, :detected)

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
          %{host: host, port: port, protocol: protocol, scheme: :https}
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
          %{host: host, port: port, protocol: nil, scheme: :https, error: true}
        )

        {:error, reason}
    end
  end

  defp transport_opts(:https, tenant_id, hostname)
       when is_binary(tenant_id) and is_binary(hostname) do
    case CertificateVerifier.get_ssl_options(tenant_id, hostname) do
      {:ok, ssl_opts} ->
        # Merge with HTTP/2-specific TLS options
        {:ok,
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

  defp transport_opts(_scheme, _tenant_id, _hostname), do: {:ok, []}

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
    body_size = byte_size(body)

    # Read flow control settings from connection (server-advertised values)
    # Falls back to HTTP/2 spec defaults if not available
    initial_window_size = get_server_setting(conn, :initial_window_size, 65_535)
    max_frame_size = get_server_setting(conn, :max_frame_size, 16_384)

    # Calculate actual header size for more accurate window management
    # HTTP/2 uses HPACK compression, but we estimate conservatively:
    # - Each header: name + value + ~32 bytes HPACK overhead
    # - Safety margin: 500 additional bytes for frame headers and edge cases
    estimated_headers_size =
      Enum.reduce(filtered_headers, 500, fn {name, value}, acc ->
        acc + byte_size(name) + byte_size(value) + 32
      end)

    # Use slightly under initial window to leave headroom for headers
    # If headers are larger than window, force streaming (max_inline = 0)
    max_inline_body_size = max(0, initial_window_size - estimated_headers_size)

    Logger.debug(
      "[HTTP/2 Pool] make_request: body_size=#{body_size}, initial_window=#{initial_window_size}, max_inline=#{max_inline_body_size}, protocol=#{inspect(Mint.HTTP.protocol(conn))}"
    )

    if body_size > max_inline_body_size do
      # Convert large binary body to streaming to handle flow control
      Logger.debug(
        "[HTTP/2 Pool] Converting #{body_size} byte body to streaming (exceeds #{max_inline_body_size})"
      )

      stream_fn = binary_to_stream_fn(body, 0, body_size, max_frame_size)

      case Mint.HTTP.request(conn, method, path, filtered_headers, :stream) do
        {:ok, conn, ref} ->
          # Return streaming tuple like function bodies
          {:ok_streaming, conn, ref, stream_fn}

        {:error, conn, reason} ->
          {:error, conn, reason}
      end
    else
      # Small body - check connection window before sending inline
      conn_window = Mint.HTTP2.get_window_size(conn, :connection)

      # Need headroom for headers + body in connection window
      required_window = body_size + estimated_headers_size

      if conn_window < required_window do
        # Connection window too small - convert to streaming to handle flow control
        Logger.debug(
          "[HTTP/2 Pool] Connection window too small (#{conn_window} < #{required_window}), using streaming"
        )

        stream_fn = binary_to_stream_fn(body, 0, body_size, max_frame_size)

        case Mint.HTTP.request(conn, method, path, filtered_headers, :stream) do
          {:ok, conn, ref} ->
            {:ok_streaming, conn, ref, stream_fn}

          {:error, conn, reason} ->
            {:error, conn, reason}
        end
      else
        # Connection window OK - send inline
        Mint.HTTP.request(conn, method, path, filtered_headers, body)
      end
    end
  end

  defp make_request(conn, path, method, headers, body) do
    method = normalize_method(method)

    # Filter out HTTP/1.1-only headers that are forbidden in HTTP/2
    filtered_headers = filter_http2_headers(headers)

    Mint.HTTP.request(conn, method, path, filtered_headers, body)
  end

  # Get server setting from connection, with fallback for HTTP/1.1 or unavailable settings
  defp get_server_setting(conn, setting, default) do
    if Mint.HTTP.protocol(conn) == :http2 do
      Mint.HTTP2.get_server_setting(conn, setting) || default
    else
      default
    end
  end

  # Convert a binary body to a streaming function that yields chunks
  defp binary_to_stream_fn(_body, offset, total_size, _chunk_size) when offset >= total_size do
    fn -> :eof end
  end

  defp binary_to_stream_fn(body, offset, total_size, chunk_size) do
    fn ->
      remaining = total_size - offset
      actual_chunk_size = min(chunk_size, remaining)
      chunk = binary_part(body, offset, actual_chunk_size)
      next_offset = offset + actual_chunk_size

      if next_offset >= total_size do
        {:ok, chunk, fn -> :eof end}
      else
        {:ok, chunk, binary_to_stream_fn(body, next_offset, total_size, chunk_size)}
      end
    end
  end

  # Drain any pending socket messages from the mailbox after connection setup.
  # This is important for HTTP/2 in active mode to process SETTINGS frames.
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

  # h2c-specific drain: waits up to 100ms for the server's first response so we can
  # detect immediate rejections (HTTP/1.1-only servers) before spawning a body streamer.
  # Returns {:ok, conn} on success or {:error, reason} if the server immediately rejects.
  #
  # Using after 0 (drain_pending_messages) misses the server's close/error if it arrives
  # after the drain call runs. This causes the body streamer to be spawned and consume
  # bytes from the inbound socket before the h2c failure is detected. The HTTP/1.1
  # fallback then gets a truncated body stream, causing Content-Length mismatches and 504s.
  defp drain_h2c_initial_messages(conn) do
    receive do
      {:ssl, _socket, _data} = message -> process_h2c_drain_message(conn, message)
      {:tcp, _socket, _data} = message -> process_h2c_drain_message(conn, message)
      {:ssl_closed, _socket} = message -> process_h2c_drain_message(conn, message)
      {:tcp_closed, _socket} = message -> process_h2c_drain_message(conn, message)
      {:ssl_error, _socket, _reason} = message -> process_h2c_drain_message(conn, message)
      {:tcp_error, _socket, _reason} = message -> process_h2c_drain_message(conn, message)
    after
      # 100ms is sufficient for local servers (TestServer/Bandit) and real HTTP/2 servers
      # which send SETTINGS almost immediately. Servers that don't respond within 100ms
      # are assumed to speak HTTP/2 (slow network or high-load server).
      100 -> {:ok, conn}
    end
  end

  # After receiving the first message, drain any immediately-available follow-ups.
  defp drain_h2c_followup(conn) do
    receive do
      {:ssl, _socket, _data} = message -> process_h2c_drain_message(conn, message)
      {:tcp, _socket, _data} = message -> process_h2c_drain_message(conn, message)
      {:ssl_closed, _socket} = message -> process_h2c_drain_message(conn, message)
      {:tcp_closed, _socket} = message -> process_h2c_drain_message(conn, message)
      {:ssl_error, _socket, _reason} = message -> process_h2c_drain_message(conn, message)
      {:tcp_error, _socket, _reason} = message -> process_h2c_drain_message(conn, message)
    after
      0 -> {:ok, conn}
    end
  end

  defp process_h2c_drain_message(conn, message) do
    case Mint.HTTP.stream(conn, message) do
      {:ok, conn, _responses} -> drain_h2c_followup(conn)
      {:error, _conn, reason, _responses} -> {:error, reason}
    end
  end

  # Spawn a process to stream body chunks from the client socket to the HTTP/2 connection
  # Uses synchronous calls to implement proper HTTP/2 flow control backpressure:
  # - When upstream window is exhausted, the call blocks
  # - This stops reading from client (stream_fn not called)
  # - Client's window fills up, client stops sending
  # - When upstream sends WINDOW_UPDATE, blocked calls complete
  # - This propagates backpressure end-to-end
  defp spawn_body_streamer(pool, request_ref, stream_fn) do
    spawn(fn ->
      stream_body_chunks_to_pool(pool, request_ref, stream_fn)
    end)
  end

  defp stream_body_chunks_to_pool(pool, request_ref, stream_fn) do
    case stream_fn.() do
      {:ok, chunk, next_fn} when is_binary(chunk) ->
        # Use synchronous call for backpressure - blocks when window exhausted
        case :gen_statem.call(
               pool,
               {:stream_body_chunk, request_ref, chunk},
               Defaults.body_chunk_call_timeout_ms()
             ) do
          :ok ->
            # Chunk accepted, continue with next
            stream_body_chunks_to_pool(pool, request_ref, next_fn)

          {:error, :request_gone} ->
            # Request was cancelled, stop streaming
            Logger.debug("[HTTP/2 Pool] Request gone during body streaming, stopping")

          {:error, reason} ->
            # Other error, stop streaming
            Logger.warning("[HTTP/2 Pool] Body chunk rejected: #{inspect(reason)}, stopping")
        end

      :eof ->
        # Signal end of body (can use cast since EOF is lightweight)
        :gen_statem.cast(pool, {:stream_body_eof, request_ref})

      {:eof, trailers} ->
        # Signal end of body with trailing headers
        :gen_statem.cast(pool, {:stream_body_eof_with_trailers, request_ref, trailers})

      {:error, reason} ->
        # Signal error
        Logger.error("[HTTP/2 Pool] Body stream error: #{inspect(reason)}")
        :gen_statem.cast(pool, {:stream_body_error, request_ref, reason})
    end
  catch
    :exit, {:timeout, _} ->
      Logger.error("[HTTP/2 Pool] Body streaming timeout - upstream not accepting data")
      :gen_statem.cast(pool, {:stream_body_error, request_ref, :timeout})

    :exit, reason ->
      Logger.error("[HTTP/2 Pool] Body streaming failed: #{inspect(reason)}")
  end

  # Flush pending body chunks after WINDOW_UPDATE is processed
  # Tries to send queued chunks, replies to callers when successful
  # Returns {new_state, reply_actions}
  defp flush_pending_body_chunks(state) do
    if map_size(state.pending_body_chunks) == 0 do
      {state, []}
    else
      # Check connection window size first - if it's 0, no stream can make progress
      conn_window = Mint.HTTP2.get_window_size(state.conn, :connection)

      if conn_window <= 0 do
        # Connection window exhausted, skip flushing entirely
        Logger.debug(
          "[HTTP/2 Pool] Skipping flush - connection window exhausted (#{conn_window})"
        )

        {state, []}
      else
        # Try to flush each stream's queue
        Enum.reduce(state.pending_body_chunks, {state, []}, fn {request_ref, queue},
                                                               {acc_state, acc_actions} ->
          flush_request_body_queue(acc_state, request_ref, queue, acc_actions)
        end)
      end
    end
  end

  defp flush_request_body_queue(state, request_ref, queue, actions) do
    case :queue.out(queue) do
      {:empty, _} ->
        # Queue empty, remove it
        new_pending = Map.delete(state.pending_body_chunks, request_ref)
        {%{state | pending_body_chunks: new_pending}, actions}

      {{:value, {from, chunk}}, rest_queue} ->
        # Try to send the chunk
        case Mint.HTTP.stream_request_body(state.conn, request_ref, chunk) do
          {:ok, conn} ->
            # Chunk sent, reply to caller and continue flushing
            new_actions = [{:reply, from, :ok} | actions]
            state = %{state | conn: conn}

            if :queue.is_empty(rest_queue) do
              new_pending = Map.delete(state.pending_body_chunks, request_ref)
              {%{state | pending_body_chunks: new_pending}, new_actions}
            else
              flush_request_body_queue(state, request_ref, rest_queue, new_actions)
            end

          {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, type, size}}} ->
            # Window too small for this chunk — try to split and send a partial
            state = %{state | conn: conn}

            flush_with_splitting(
              state,
              request_ref,
              chunk,
              from,
              rest_queue,
              actions,
              type,
              size
            )

          {:error, conn, reason} ->
            # Other error, reply with error and continue with rest
            Logger.error("[HTTP/2 Pool] Failed to flush body chunk: #{inspect(reason)}")
            new_actions = [{:reply, from, {:error, reason}} | actions]
            state = %{state | conn: conn}
            flush_request_body_queue(state, request_ref, rest_queue, new_actions)
        end
    end
  end

  # Handle split-and-send result during queue flushing.
  # Extracted from flush_request_body_queue to reduce cyclomatic complexity.
  defp flush_with_splitting(state, request_ref, chunk, from, rest_queue, actions, type, size) do
    case split_and_send_partial(state, request_ref, chunk, type, size) do
      {:full_sent, state} ->
        # Window recovered — whole chunk sent, reply to caller and continue
        new_actions = [{:reply, from, :ok} | actions]

        if :queue.is_empty(rest_queue) do
          new_pending = Map.delete(state.pending_body_chunks, request_ref)
          {%{state | pending_body_chunks: new_pending}, new_actions}
        else
          flush_request_body_queue(state, request_ref, rest_queue, new_actions)
        end

      {:partial_sent, state, remaining} ->
        # Sent what fits, queue remaining with same caller, stop flushing this request
        new_queue = :queue.in_r({from, remaining}, rest_queue)
        new_pending = Map.put(state.pending_body_chunks, request_ref, new_queue)
        {%{state | pending_body_chunks: new_pending}, actions}

      {:no_window, state} ->
        # No window at all, re-queue original chunk and stop
        new_queue = :queue.in_r({from, chunk}, rest_queue)
        new_pending = Map.put(state.pending_body_chunks, request_ref, new_queue)
        {%{state | pending_body_chunks: new_pending}, actions}

      {:send_error, state, reason} ->
        # Real error — reply with error to caller and continue with rest
        new_actions = [{:reply, from, {:error, reason}} | actions]
        flush_request_body_queue(state, request_ref, rest_queue, new_actions)
    end
  end

  # Send a body chunk, splitting it when it exceeds the HTTP/2 flow control window.
  # Returns a gen_statem action tuple for use in connected/3 callback handlers.
  #
  # When Mint rejects a chunk with {:exceeds_window_size, type, available_size}, the chunk
  # is larger than the flow control window. Without splitting, the entire chunk gets queued
  # and retried after WINDOW_UPDATE — but if the chunk is larger than the *initial* window
  # (65,535 bytes), it will always exceed the window, causing a permanent deadlock.
  #
  # The fix: send the portion that fits within the available window, then queue the remainder.
  defp send_body_chunk_with_splitting(state, request_ref, from, chunk) do
    case Mint.HTTP.stream_request_body(state.conn, request_ref, chunk) do
      {:ok, conn} ->
        {:keep_state, %{state | conn: conn}, [{:reply, from, :ok}]}

      {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, type, size}}} ->
        state = %{state | conn: conn}

        case split_and_send_partial(state, request_ref, chunk, type, size) do
          {:full_sent, state} ->
            # Window recovered — whole chunk sent successfully
            {:keep_state, state, [{:reply, from, :ok}]}

          {:partial_sent, state, remaining} ->
            # Sent what fits, queue remaining — caller blocks until remaining is flushed
            queue = :queue.in({from, remaining}, :queue.new())
            new_pending = Map.put(state.pending_body_chunks, request_ref, queue)
            {:keep_state, %{state | pending_body_chunks: new_pending}}

          {:no_window, state} ->
            # No window available at all — queue entire chunk
            Logger.debug(
              "[HTTP/2 Pool] Window exhausted (#{type}: #{size}), queueing #{byte_size(chunk)} byte body chunk"
            )

            queue = :queue.in({from, chunk}, :queue.new())
            new_pending = Map.put(state.pending_body_chunks, request_ref, queue)
            {:keep_state, %{state | pending_body_chunks: new_pending}}

          {:send_error, state, reason} ->
            {:keep_state, state, [{:reply, from, {:error, reason}}]}
        end

      {:error, conn, reason} ->
        Logger.error("[HTTP/2 Pool] Failed to stream body chunk: #{inspect(reason)}")
        {:keep_state, %{state | conn: conn}, [{:reply, from, {:error, reason}}]}
    end
  end

  # Try to split a chunk and send the portion that fits in the available window.
  # Uses Mint's get_window_size to determine the sendable amount, since the `size`
  # from the error is the window size at rejection time (may be stale due to races).
  # Returns {:full_sent, updated_state}, {:partial_sent, updated_state, remaining_binary},
  # {:no_window, updated_state}, or {:send_error, updated_state, reason}.
  defp split_and_send_partial(state, request_ref, chunk, _type, _error_size) do
    # Check both stream and connection windows — take the minimum
    conn_window = Mint.HTTP2.get_window_size(state.conn, :connection)

    available =
      try do
        stream_window = Mint.HTTP2.get_window_size(state.conn, {:request, request_ref})
        min(stream_window, conn_window)
      catch
        :error, %ArgumentError{} -> conn_window
      end

    if available > 0 do
      sendable = min(available, byte_size(chunk))
      <<to_send::binary-size(sendable), remaining::binary>> = chunk

      case Mint.HTTP.stream_request_body(state.conn, request_ref, to_send) do
        {:ok, conn} when remaining == <<>> ->
          # Window recovered since the failed send — whole chunk went through
          {:full_sent, %{state | conn: conn}}

        {:ok, conn} ->
          Logger.debug(
            "[HTTP/2 Pool] Split oversized chunk: sent #{sendable}/#{byte_size(chunk)} bytes, #{byte_size(remaining)} remaining"
          )

          {:partial_sent, %{state | conn: conn}, remaining}

        {:error, conn, reason} ->
          Logger.error(
            "[HTTP/2 Pool] Failed to send partial body chunk (#{sendable}/#{byte_size(chunk)} bytes): #{inspect(reason)}"
          )

          {:send_error, %{state | conn: conn}, reason}
      end
    else
      {:no_window, state}
    end
  end

  # Clean up pending body chunks for a specific request, replying with errors to blocked callers
  defp cleanup_pending_body_chunks(state, request_ref) do
    case Map.get(state.pending_body_chunks, request_ref) do
      nil ->
        state

      queue ->
        # Reply with error to all blocked callers in the queue
        :queue.to_list(queue)
        |> Enum.each(fn {from, _chunk} ->
          :gen_statem.reply(from, {:error, :request_cancelled})
        end)

        # Remove from pending
        new_pending = Map.delete(state.pending_body_chunks, request_ref)
        %{state | pending_body_chunks: new_pending}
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
    # A request is complete when:
    # 1. Response is done (:done received), AND
    # 2. Either no streaming body, OR body EOF was sent
    {completed, pending} =
      Map.split_with(new_state.requests, fn {_ref, request_state} ->
        response_done =
          Enum.any?(request_state.responses, fn
            {:done, _} -> true
            _ -> false
          end)

        body_done =
          !Map.get(request_state, :streaming_body, false) ||
            Map.get(request_state, :body_eof_sent, false)

        response_done && body_done
      end)

    # Signal completion for completed requests via callbacks
    Enum.each(completed, fn {_ref, request_state} ->
      response =
        if request_state.callback do
          build_streaming_response_summary(
            request_state.meta,
            request_state.bytes_received,
            state.protocol,
            state.host,
            state.outbound_connection_id
          )
        else
          build_response(
            request_state.meta,
            request_state.responses,
            state.protocol,
            state.host,
            state.outbound_connection_id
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

    # Accumulate connection-level stats from completed requests
    final_state =
      Enum.reduce(completed, %{new_state | requests: pending}, fn {_ref, req_state}, acc ->
        %{
          acc
          | request_count: acc.request_count + 1,
            bytes_received: acc.bytes_received + Map.get(req_state, :bytes_received, 0)
        }
      end)

    # Decrement streaming_request_count for completed streaming requests
    # Uses streaming_delta/1 to stay consistent with the increment path
    completed_streaming =
      Enum.count(completed, fn {_ref, req} -> streaming_delta(Map.get(req, :callback)) == 1 end)

    new_count = final_state.streaming_request_count - completed_streaming

    if new_count < 0 do
      Logger.warning(
        "[HTTP/2 Pool] streaming_request_count went negative (#{new_count}) for #{state.host}:#{state.port}"
      )
    end

    final_state = %{final_state | streaming_request_count: max(0, new_count)}

    # Clean up flow control and pending body chunks for completed streams
    final_state =
      Enum.reduce(completed, final_state, fn {ref, _}, acc_state ->
        acc_state
        |> cleanup_stream_flow_control(ref)
        |> cleanup_pending_body_chunks(ref)
      end)

    if map_size(completed) > 0 do
      update_ets_capacity(final_state)
    end

    {final_state, []}
  end

  defp handle_responses_state(state, responses) do
    Enum.reduce(responses, state, &handle_single_response/2)
  end

  defp handle_single_response({:status, ref, status}, state) do
    update_request(state, ref, fn request_state ->
      if request_state.callback do
        request_state.callback.({:pool_info, self(), ref})
        request_state.callback.({:status, status})
      end

      %{
        request_state
        | meta: Map.put(request_state.meta, :status, status),
          responses: request_state.responses ++ [{:status, status}]
      }
    end)
  end

  defp handle_single_response({:headers, ref, headers}, state) do
    update_request(state, ref, fn request_state ->
      body_started = Map.get(request_state.meta, :body_started, false)

      if body_started do
        # Second headers event after data — these are trailers
        if request_state.callback, do: request_state.callback.({:trailers, headers})
        existing_trailers = Map.get(request_state.meta, :trailers, [])

        %{
          request_state
          | meta: Map.put(request_state.meta, :trailers, existing_trailers ++ headers),
            responses: request_state.responses ++ [{:trailers, headers}]
        }
      else
        if request_state.callback, do: request_state.callback.({:headers, headers})
        existing_headers = Map.get(request_state.meta, :headers, [])

        %{
          request_state
          | meta: Map.put(request_state.meta, :headers, existing_headers ++ headers),
            responses: request_state.responses ++ [{:headers, headers}]
        }
      end
    end)
  end

  defp handle_single_response({:data, ref, data}, state) do
    chunk_size = byte_size(data)

    state
    |> update_request(ref, &handle_data_response(&1, data, chunk_size))
    |> update_flow_control_buffers(ref, chunk_size)
    |> maybe_acknowledge_data(ref)
  end

  defp handle_single_response({:done, ref}, state) do
    state
    |> flush_stream_pending_ack(ref)
    |> update_request(ref, fn request_state ->
      %{request_state | responses: request_state.responses ++ [{:done, ref}]}
    end)
  end

  defp handle_single_response({:error, ref, error}, state) do
    update_request(state, ref, fn request_state ->
      %{request_state | responses: request_state.responses ++ [{:error, error}, {:done, ref}]}
    end)
  end

  defp handle_single_response({:window_update, _type, _increment}, state), do: state
  defp handle_single_response(_other, state), do: state

  defp handle_data_response(request_state, data, chunk_size) do
    if request_state.callback, do: request_state.callback.({:data, data})

    signal_activity(
      request_state.completion_callback,
      request_state.caller_ref,
      chunk_size
    )

    meta = Map.put(request_state.meta, :body_started, true)

    if request_state.callback do
      %{request_state | bytes_received: request_state.bytes_received + chunk_size, meta: meta}
    else
      %{
        request_state
        | responses: request_state.responses ++ [{:data, data}],
          bytes_received: request_state.bytes_received + chunk_size,
          meta: meta
      }
    end
  end

  defp update_request(state, ref, fun) do
    case Map.get(state.requests, ref) do
      nil ->
        state

      request_data ->
        %{state | requests: Map.put(state.requests, ref, fun.(request_data))}
    end
  end

  # ============================================================================
  # Inbound Window Expansion
  # ============================================================================

  # The HTTP/2 default receive window is 64KB for both connection and stream levels.
  # At 20ms RTT this caps throughput at ~3 MB/s, far below what the link supports.
  #
  # We defer expansion until the first {:data_sent} confirmation, meaning data is
  # genuinely flowing to the downstream client and the upstream is worth unthrottling.
  #
  # Two complementary mechanisms:
  #   - Connection window: inject extra bytes into Mint's pending counter before the
  #     next WINDOW_UPDATE flush. Mint's public API caps acknowledgments at received
  #     bytes, so we write the struct field directly to send a proactive increment.
  #   - Stream windows: put_settings/2 (proper Mint API) tells the server to raise
  #     its initial_window_size, immediately adjusting all currently open streams.
  # Once expanded, cached_window_bytes is frozen at the tier active during expansion.
  # If memory pressure increases later, the soft backpressure threshold won't tighten —
  # the 16 MB connection alarm (check_buffer_alarm) is the intended hard safety fallback.
  # Retroactive window shrinking is not possible in HTTP/2 (RFC 7540 §6.9.2).
  defp maybe_expand_inbound_windows(%{flow_control: %{inbound_windows_expanded: true}} = state) do
    state
  end

  defp maybe_expand_inbound_windows(state) do
    target = FlowControlConfig.effective_window_bytes()
    # Refresh cached_window_bytes so update_flow_control_buffers uses an up-to-date value
    # without reading persistent_term on every incoming DATA frame.
    state = %{state | flow_control: %{state.flow_control | cached_window_bytes: target}}
    # RFC 7540 mandated initial window size
    h2_default = 65_535

    # Skip if memory pressure is at the lowest tier — nothing to expand.
    # When the tier is at the H2 default, rate-limit the retry_after struct update to
    # once per 30 s. The persistent_term read (effective_window_bytes) already happened
    # above; this guard only avoids the struct copy on most ticks.
    now = System.monotonic_time(:millisecond)

    if target <= h2_default do
      if now >= state.flow_control.inbound_expansion_retry_after do
        new_fc = %{state.flow_control | inbound_expansion_retry_after: now + 30_000}
        %{state | flow_control: new_fc}
      else
        state
      end
    else
      growth = target - h2_default
      # Note: target is a snapshot of the adaptive window at expansion time.
      # Once inbound_windows_expanded is set, cached_window_bytes is frozen at the
      # tier that was active during expansion (the guard clause fast-returns without
      # refreshing the cache). If the memory-pressure tier drops afterwards, the soft
      # backpressure check in update_flow_control_buffers/3 won't tighten — the 16 MB
      # connection alarm (check_buffer_alarm) remains the hard safety limit.
      # Retroactive window shrinking is not possible in HTTP/2 (RFC 7540 §6.9.2).
      # Conversely, if the tier increases after expansion, existing connections keep
      # the smaller window; only new or not-yet-expanded connections use the higher tier.

      # Grow the connection-level receive window by injecting extra pending bytes and
      # immediately flushing them as a WINDOW_UPDATE (stream_id=0).
      # On error: discard Mint's returned conn (which may carry injected bytes) and
      # retain state.conn (pre-mutation) so growth bytes are not accumulated. The flag
      # stays false, allowing a retry on the next {:data_sent}.
      # Defensive: Mint's :pending_connection_window_update is an internal struct
      # field. Guard against renames/removals to avoid crashing on a Mint update.
      # Mint fork: {:mint, github: "johan-carlsson/mint", branch: "flow-control"} (mix.exs).
      # If the field disappears after a Mint upgrade, remove this block entirely; stream
      # windows via put_settings/2 below still provide meaningful expansion on their own.
      {conn, connection_expanded} =
        if state.flow_control.inbound_connection_expanded do
          {state.conn, true}
        else
          if is_map_key(state.conn, :pending_connection_window_update) do
            updated = %{
              state.conn
              | pending_connection_window_update:
                  state.conn.pending_connection_window_update + growth
            }

            case Mint.HTTP2.acknowledge_connection_data(updated, :all) do
              {:ok, c} ->
                :telemetry.execute(
                  [:reactive_proxy, :flow_control, :window_expand],
                  %{bytes: growth},
                  %{level: :connection, host: state.host, port: state.port}
                )

                {c, true}

              {:error, _c, reason} ->
                Logger.warning(
                  "[HTTP/2 Pool] Failed to expand connection receive window: #{inspect(reason)}"
                )

                # Discard the mutated conn — return the pre-mutation state.conn so growth
                # bytes are not retained. Safe to retry on the next {:data_sent}.
                {state.conn, false}
            end
          else
            Logger.warning(
              "[HTTP/2 Pool] Skipping connection window expansion: Mint internal field " <>
                ":pending_connection_window_update not found — update Mint or remove this workaround"
            )

            # false: field absent in this Mint build, intentionally allow retry on future
            # {:data_sent} ticks (e.g. after a Mint hot-reload). The warning above has
            # already been emitted; stream-level expansion via put_settings still proceeds.
            {state.conn, false}
          end
        end

      # Grow stream-level receive windows via SETTINGS(initial_window_size).
      # The server applies this to all currently open streams immediately.
      # Safe to retry on failure (put_settings is idempotent in terms of window state).
      # inbound_windows_expanded is only set true when both expansions have succeeded.
      {conn, stream_expanded} =
        case Mint.HTTP2.put_settings(conn, initial_window_size: target) do
          {:ok, c} ->
            :telemetry.execute(
              [:reactive_proxy, :flow_control, :window_expand],
              %{bytes: target},
              %{level: :stream, host: state.host, port: state.port}
            )

            {c, true}

          {:error, c, reason} ->
            Logger.warning(
              "[HTTP/2 Pool] Failed to expand stream receive windows: #{inspect(reason)}"
            )

            {c, false}
        end

      new_fc = %{
        state.flow_control
        | inbound_connection_expanded: connection_expanded,
          inbound_windows_expanded: connection_expanded && stream_expanded
      }

      %{state | conn: conn, flow_control: new_fc}
    end
  end

  # ============================================================================
  # Flow Control Helpers (Cowboy-inspired threshold-based WINDOW_UPDATE)
  # ============================================================================

  # Update flow control tracking after receiving data
  # Per-stream backpressure design:
  # - Track connection-level pending and acknowledge at threshold (batched, efficient)
  # - Track stream-level pending for later acknowledgment based on client speed
  defp update_flow_control_buffers(state, ref, chunk_size) do
    fc = state.flow_control

    # Get or initialize stream flow control state
    stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, buffer_size: 0, paused: false})

    # Track both connection and stream pending bytes
    updated_stream_fc = %{
      stream_fc
      | pending_ack: stream_fc.pending_ack + chunk_size,
        buffer_size: stream_fc.buffer_size + chunk_size
    }

    pending_conn = fc.pending_connection_ack + chunk_size

    updated_fc = %{
      fc
      | pending_connection_ack: pending_conn,
        connection_buffer_size: fc.connection_buffer_size + chunk_size,
        streams: Map.put(fc.streams, ref, updated_stream_fc)
    }

    state = %{state | flow_control: updated_fc}

    # Check buffer alarm - emergency protection when total buffer exceeds limit
    state = check_buffer_alarm(state)

    # Expand inbound windows on first DATA frame. Previously deferred to {:data_sent},
    # but non-streaming responses never emit {:data_sent} (data is buffered in memory,
    # not streamed to client). Without expansion, connection/stream windows stay at the
    # 64KB default while cached_window_bytes is already 1MB, causing a deadlock:
    # buffer grows past 1MB → pool stops ACKing → upstream can't send → streams stall.
    # This call is idempotent (returns immediately once expanded).
    state = maybe_expand_inbound_windows(state)

    # Acknowledge connection window at threshold (batched for efficiency)
    # This keeps connection window large so fast streams aren't blocked by slow ones
    # BUT skip if buffer alarm is active or buffer has reached the inbound window size.
    # The inbound window check provides proportional backpressure: once the unforwarded
    # buffer equals one full window's worth, we stop granting more credit. The upstream
    # naturally slows as its window drains, capping in-memory data to ~2x the window
    # size (one window buffered + one window in flight) rather than the 16MB alarm limit.
    cond do
      state.flow_control.connection_alarmed ->
        # Buffer alarm active - withhold ALL acknowledgments to apply maximum backpressure
        state

      state.flow_control.connection_buffer_size >=
        state.flow_control.cached_window_bytes and
        state.flow_control.inbound_windows_expanded and
          state.streaming_request_count > 0 ->
        # Buffer has grown to a full window's worth — let it drain before granting more credit.
        # CRITICAL: Only apply this backpressure when windows have actually been expanded.
        # When inbound_windows_expanded=false, cached_window_bytes is the TARGET (1MB) but
        # actual windows are still at the 64KB default. Comparing buffer against a never-applied
        # target causes a permanent deadlock for non-streaming responses: buffer exceeds the
        # 1MB target → pool stops ACKing → upstream runs out of window → all streams stall
        # → buffer never drains (no {:data_sent} for non-streaming) → deadlock.
        #
        # CRITICAL: Only apply when at least one streaming (callback-based) request is active.
        # Non-streaming responses buffer ALL data in gen_statem memory until {:done} — there is
        # no consumer to "drain" the buffer. Withholding connection WINDOW_UPDATEs when only
        # non-streaming requests are active causes a total deadlock: buffer can't decrease
        # (no {:data_sent}), streams can't complete (no connection window), connection window
        # can't be refreshed (buffer check blocks it). Memory is bounded by
        # MAX_CONCURRENT_STREAMS × response_size, which HTTP/2 already enforces.
        :telemetry.execute(
          [:reactive_proxy, :flow_control, :backpressure_active],
          %{
            buffer_size: state.flow_control.connection_buffer_size,
            window_bytes: state.flow_control.cached_window_bytes,
            pending_ack: state.flow_control.pending_connection_ack
          },
          %{
            host: state.host,
            port: state.port,
            open_streams: map_size(state.requests),
            expanded: state.flow_control.inbound_windows_expanded
          }
        )

        state

      FlowControlConfig.should_acknowledge_connection?(pending_conn) ->
        case Mint.HTTP2.acknowledge_connection_data(state.conn, :all) do
          {:ok, conn} ->
            :telemetry.execute(
              [:reactive_proxy, :flow_control, :window_update],
              %{bytes: pending_conn},
              %{level: :connection_immediate, host: state.host, port: state.port}
            )

            %{state | conn: conn, flow_control: %{state.flow_control | pending_connection_ack: 0}}

          {:error, conn, reason} ->
            Logger.warning("[FC] Failed to acknowledge connection data: #{inspect(reason)}")
            %{state | conn: conn}
        end

      true ->
        state
    end
  end

  # Flush pending connection WINDOW_UPDATEs after buffer drains.
  # Called from both the {:data_sent} handler and update_flow_control_buffers
  # to break the deadlock where:
  # 1. Buffer exceeded cached_window_bytes → pool stopped acknowledging
  # 2. Writer drained buffer via {:data_sent}
  # 3. But update_flow_control_buffers (the only acknowledge path) needs new DATA
  # 4. Upstream can't send DATA because pool hasn't sent WINDOW_UPDATE → deadlock
  #
  # The `force` flag bypasses the 160KB batching threshold. It must be set when
  # called from the {:data_sent} path: after the buffer drains, any pending ack
  # (even < 160KB) must be flushed immediately or upstream stalls waiting for a
  # WINDOW_UPDATE that the normal threshold path would defer indefinitely.
  defp maybe_flush_pending_connection_ack(state, force \\ false) do
    if should_flush_connection_ack?(state, force) do
      do_flush_connection_ack(state)
    else
      state
    end
  end

  defp should_flush_connection_ack?(state, force) do
    fc = state.flow_control

    # Only gate on buffer size when windows have been expanded (so cached_window_bytes
    # reflects the actual window, not just the target). When not expanded, the 1MB target
    # is meaningless and blocking flushes causes the same deadlock as in update_flow_control_buffers.
    # Buffer is OK to flush when:
    # - buffer hasn't reached window size, OR
    # - windows haven't been expanded yet (cached_window_bytes is meaningless), OR
    # - no streaming requests are active (non-streaming data can only drain on stream completion)
    buffer_ok =
      fc.connection_buffer_size < fc.cached_window_bytes or !fc.inbound_windows_expanded or
        state.streaming_request_count == 0

    !fc.connection_alarmed and
      fc.pending_connection_ack > 0 and
      buffer_ok and
      (force or FlowControlConfig.should_acknowledge_connection?(fc.pending_connection_ack))
  end

  defp do_flush_connection_ack(state) do
    fc = state.flow_control

    case Mint.HTTP2.acknowledge_connection_data(state.conn, :all) do
      {:ok, conn} ->
        :telemetry.execute(
          [:reactive_proxy, :flow_control, :window_update],
          %{bytes: fc.pending_connection_ack},
          %{level: :connection_deferred, host: state.host, port: state.port}
        )

        %{state | conn: conn, flow_control: %{fc | pending_connection_ack: 0}}

      {:error, conn, reason} ->
        Logger.warning("[FC] Failed to flush pending connection ack: #{inspect(reason)}")

        if Mint.HTTP2.open?(conn) do
          %{state | conn: conn}
        else
          Logger.error("[FC] Connection no longer open after failed ack — alarming")
          %{state | conn: conn, flow_control: %{fc | connection_alarmed: true}}
        end
    end
  end

  # Check if buffer alarm should be triggered or cleared
  defp check_buffer_alarm(state) do
    fc = state.flow_control
    max_buffer = FlowControlConfig.get(:max_connection_buffer_size_bytes)

    cond do
      # Trigger alarm when buffer exceeds limit
      fc.connection_buffer_size >= max_buffer and not fc.connection_alarmed ->
        Logger.warning(
          "[HTTP/2 Pool] Buffer alarm TRIGGERED: #{fc.connection_buffer_size} bytes >= #{max_buffer} limit"
        )

        :telemetry.execute(
          [:reactive_proxy, :flow_control, :buffer_alarm],
          %{buffer_size: fc.connection_buffer_size, limit: max_buffer},
          %{state: :triggered, host: state.host, port: state.port}
        )

        %{state | flow_control: %{fc | connection_alarmed: true}}

      # Clear alarm when buffer drops below 75% (hysteresis to prevent oscillation)
      fc.connection_alarmed and
          fc.connection_buffer_size < FlowControlConfig.alarm_clear_threshold() ->
        Logger.info(
          "[HTTP/2 Pool] Buffer alarm CLEARED: #{fc.connection_buffer_size} bytes < #{FlowControlConfig.alarm_clear_threshold()} threshold"
        )

        :telemetry.execute(
          [:reactive_proxy, :flow_control, :buffer_alarm],
          %{
            buffer_size: fc.connection_buffer_size,
            threshold: FlowControlConfig.alarm_clear_threshold()
          },
          %{state: :cleared, host: state.host, port: state.port}
        )

        %{state | flow_control: %{fc | connection_alarmed: false}}

      true ->
        state
    end
  end

  # Maybe send stream-level WINDOW_UPDATE based on thresholds
  # Per-stream backpressure: only controls stream window, connection already acknowledged
  defp maybe_acknowledge_data(state, ref) do
    fc = state.flow_control
    stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, paused: false})

    cond do
      # Writer signaled pause - don't acknowledge stream to apply upstream backpressure
      # This only affects THIS stream; other streams continue at full speed
      stream_fc.paused ->
        state

      # Check if stream threshold reached
      FlowControlConfig.should_acknowledge_stream?(stream_fc.pending_ack) ->
        do_acknowledge_stream_data(state, ref)

      # Non-streaming responses: acknowledge immediately regardless of threshold.
      # These responses buffer data in memory (no {:data_sent} consumer to drain).
      # Without immediate ack, pending bytes can land just below the threshold
      # (e.g. 32767 < 32768) and NEVER trigger a WINDOW_UPDATE — the stream
      # window stays at 0, upstream can't send remaining data, stream never
      # completes, and the connection buffer fills until connection-level
      # WINDOW_UPDATEs are also blocked → total deadlock.
      stream_fc.pending_ack > 0 and not streaming_request?(state, ref) ->
        do_acknowledge_stream_data(state, ref)

      true ->
        state
    end
  end

  # Check if a request has a streaming callback (data is forwarded to writer as it arrives)
  # vs non-streaming (data is buffered in gen_statem until response is complete)
  defp streaming_request?(state, ref) do
    case Map.get(state.requests, ref) do
      %{callback: cb} when cb != nil -> true
      _ -> false
    end
  end

  defp streaming_delta(nil), do: 0
  defp streaming_delta(_callback), do: 1

  defp log_health_check_status(state, now, pending_count) do
    stuck_streams =
      Enum.filter(state.requests, fn {_ref, req} ->
        case Map.get(req, :start_time) do
          nil -> false
          start -> now - start > @stuck_stream_threshold_us
        end
      end)

    stuck_count = length(stuck_streams)
    fc = state.flow_control
    {:message_queue_len, mq_len} = Process.info(self(), :message_queue_len)

    oldest_stream_age_ms =
      state.requests
      |> Enum.map(fn {_ref, req} ->
        case Map.get(req, :start_time) do
          nil -> 0
          start -> div(now - start, 1000)
        end
      end)
      |> Enum.max(fn -> 0 end)

    if stuck_count > 0 do
      conn_open? = state.conn != nil and Mint.HTTP.open?(state.conn)
      conn_writable? = state.conn != nil and Mint.HTTP.open?(state.conn, :write)

      Logger.error("""
      [HTTP/2 Pool HEALTH CHECK] STUCK STREAMS DETECTED for #{state.host}:#{state.port}
        pool=#{inspect(state.name)} state=connected
        open_streams=#{pending_count} stuck_streams=#{stuck_count} max_streams=#{inspect(state.max_streams)}
        oldest_stream_age=#{oldest_stream_age_ms}ms
        conn_open=#{conn_open?} conn_writable=#{conn_writable?}
        mailbox_len=#{mq_len}
        fc.pending_connection_ack=#{fc.pending_connection_ack}
        fc.connection_buffer_size=#{fc.connection_buffer_size}
        fc.connection_alarmed=#{fc.connection_alarmed}
        fc.cached_window_bytes=#{fc.cached_window_bytes}
        fc.inbound_windows_expanded=#{fc.inbound_windows_expanded}
        active_fc_streams=#{map_size(fc.streams)}
        pending_body_chunks=#{map_size(state.pending_body_chunks)}
      """)

      # Log details of stuck streams (cap at 5 to avoid log burst)
      stuck_streams
      |> Enum.take(5)
      |> Enum.each(fn {ref, req} ->
        age_ms = div(now - (Map.get(req, :start_time) || now), 1000)
        stream_fc = Map.get(fc.streams, ref, %{pending_ack: 0, buffer_size: 0, paused: false})

        response_types =
          Enum.map_join(req.responses, ", ", fn
            {:status, s} -> "status:#{s}"
            {:headers, _} -> "headers"
            {:data, d} -> "data:#{byte_size(d)}B"
            {:done, _} -> "done"
            {:error, e} -> "error:#{inspect(e)}"
            other -> inspect(other)
          end)

        Logger.error("""
        [STUCK STREAM] ref=#{inspect(ref)} age=#{age_ms}ms
          bytes_received=#{req.bytes_received}
          responses=[#{response_types}]
          streaming_body=#{Map.get(req, :streaming_body, false)}
          body_eof_sent=#{Map.get(req, :body_eof_sent, false)}
          stream_fc.pending_ack=#{stream_fc.pending_ack}
          stream_fc.buffer_size=#{stream_fc.buffer_size}
          stream_fc.paused=#{stream_fc.paused}
        """)
      end)
    else
      Logger.debug(
        "[HTTP/2 Pool Health] #{state.host}:#{state.port} ok: " <>
          "streams=#{pending_count} oldest=#{oldest_stream_age_ms}ms mq=#{mq_len} " <>
          "fc_pending=#{fc.pending_connection_ack} fc_buffer=#{fc.connection_buffer_size}"
      )
    end
  end

  # Send stream-level WINDOW_UPDATE only (connection already acknowledged immediately)
  # Per-stream backpressure: this controls how fast the upstream sends to THIS stream
  defp do_acknowledge_stream_data(state, ref) do
    stream_fc = Map.get(state.flow_control.streams, ref, %{pending_ack: 0})
    bytes_to_ack = stream_fc.pending_ack

    if bytes_to_ack <= 0 do
      state
    else
      # Use acknowledge_stream_data which ONLY updates stream window (not connection)
      # Connection window was already acknowledged immediately in update_flow_control_buffers
      case Mint.HTTP2.acknowledge_stream_data(state.conn, ref, :all) do
        {:ok, conn} ->
          :telemetry.execute(
            [:reactive_proxy, :flow_control, :window_update],
            %{bytes: bytes_to_ack},
            %{level: :stream_only, host: state.host, port: state.port}
          )

          # Update flow control state - clear stream pending ack
          updated_stream_fc = %{stream_fc | pending_ack: 0}

          updated_fc = %{
            state.flow_control
            | streams: Map.put(state.flow_control.streams, ref, updated_stream_fc)
          }

          %{state | conn: conn, flow_control: updated_fc}

        {:error, conn, %Mint.HTTPError{reason: {:stream_not_found, _}}} ->
          # Stream was closed (received END_STREAM)
          # Connection window was already acknowledged immediately, nothing more to do
          # Just clear our tracking for this stream
          updated_stream_fc = %{stream_fc | pending_ack: 0}

          updated_fc = %{
            state.flow_control
            | streams: Map.put(state.flow_control.streams, ref, updated_stream_fc)
          }

          %{state | conn: conn, flow_control: updated_fc}

        {:error, conn, reason} ->
          # Emit telemetry for failed acknowledgment
          :telemetry.execute(
            [:reactive_proxy, :flow_control, :window_update_failed],
            %{bytes: bytes_to_ack},
            %{reason: reason, host: state.host, port: state.port}
          )

          Logger.warning("[HTTP/2 Pool] Failed to acknowledge data: #{inspect(reason)}")
          %{state | conn: conn}
      end
    end
  end

  # Flush pending acknowledgments for a specific stream (called on {:done})
  # Flush pending acknowledgments when a stream completes.
  # This is CRITICAL: we must flush connection-level pending bytes on stream completion,
  # otherwise with high thresholds the connection window can exhaust and stall all requests.
  defp flush_stream_pending_ack(state, ref) do
    stream_fc = Map.get(state.flow_control.streams, ref, %{pending_ack: 0, paused: false})
    fc = state.flow_control

    # FIX: Flush BOTH connection-level AND stream-level pending bytes on stream completion.
    # Without this, the connection window can exhaust when threshold > window size,
    # causing all subsequent requests to stall even though individual streams are done.

    # 1. Flush connection-level pending bytes (CRITICAL for preventing deadlock!)
    state =
      if fc.pending_connection_ack > 0 do
        Logger.debug(
          "[FC] Stream DONE - flushing connection pending: #{fc.pending_connection_ack}B"
        )

        case Mint.HTTP2.acknowledge_connection_data(state.conn, :all) do
          {:ok, conn} ->
            :telemetry.execute(
              [:reactive_proxy, :flow_control, :window_update],
              %{bytes: fc.pending_connection_ack},
              %{level: :connection_flush, host: state.host, port: state.port}
            )

            %{
              state
              | conn: conn,
                flow_control: %{state.flow_control | pending_connection_ack: 0}
            }

          {:error, conn, reason} ->
            Logger.warning("[FC] Failed to flush connection pending: #{inspect(reason)}")
            %{state | conn: conn}
        end
      else
        state
      end

    # 2. Flush stream-level pending bytes
    if stream_fc.pending_ack > 0 do
      do_acknowledge_stream_data(state, ref)
    else
      state
    end
  end

  # Clean up stream flow control state when stream completes
  # Note: We don't try to acknowledge remaining pending bytes here because
  # by the time {:done, ref} is received, Mint has already closed the stream.
  # The server sent END_STREAM so it doesn't need more WINDOW_UPDATE.
  defp cleanup_stream_flow_control(state, ref) do
    stream_fc = Map.get(state.flow_control.streams, ref)

    if stream_fc do
      fc = state.flow_control

      # Decrement connection buffer by stream's contribution
      new_buffer_size = max(0, fc.connection_buffer_size - stream_fc.buffer_size)

      # Remove stream and update buffer size
      updated_fc = %{
        fc
        | streams: Map.delete(fc.streams, ref),
          connection_buffer_size: new_buffer_size
      }

      state = %{state | flow_control: updated_fc}

      # Check if buffer alarm should be cleared
      check_buffer_alarm(state)
    else
      state
    end
  end

  defp build_response(meta, responses, protocol, host, outbound_connection_id) do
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

        %Response{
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
            error: error_reason,
            outbound_connection_id: outbound_connection_id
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

        %Response{
          status: Map.get(meta, :status, 200),
          headers: headers_map,
          body: body,
          trailers: Map.get(meta, :trailers, []),
          private: %{
            protocol_version: protocol,
            mint_detected: true,
            connection_type: :multiplexed,
            host: host,
            http2_multiplexed: protocol == "HTTP/2",
            outbound_connection_id: outbound_connection_id
          }
        }
    end
  end

  defp build_streaming_response_summary(
         meta,
         bytes_received,
         protocol,
         host,
         outbound_connection_id
       ) do
    # Convert headers to map format
    headers_map =
      Map.get(meta, :headers, [])
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        key_lower = String.downcase(key)
        Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
      end)

    response = %Response{
      status: Map.get(meta, :status, 200),
      headers: headers_map,
      # Empty body for streaming - body was sent via callback
      body: "",
      trailers: Map.get(meta, :trailers, []),
      private: %{
        protocol_version: protocol,
        mint_detected: true,
        connection_type: :multiplexed,
        host: host,
        http2_multiplexed: protocol == "HTTP/2",
        # Include streaming metadata
        streaming: true,
        outbound_connection_id: outbound_connection_id
      }
    }

    # Put bytes_received at the top level so inbound_response_body_size can find it.
    # (It was previously only inside private, which doesn't match the pattern.)
    Map.put(response, :bytes_received, bytes_received)
  end

  # --- Connection stats ---

  defp connection_stats(state) do
    %{
      request_count: state.request_count,
      bytes_sent: state.bytes_sent,
      bytes_received: state.bytes_received,
      tenant_id: state.tenant_id
    }
  end

  # --- Outbound connection recording ---

  defp record_outbound_open(conn, scheme, host, port, tenant_id, protocol, handshake_duration_us) do
    # Extract TLS info for HTTPS connections
    {tls_info, cert_info} =
      if scheme == :https do
        socket = Mint.HTTP.get_socket(conn)
        tls = TlsInfoExtractor.extract_tls_info(socket)
        alpn = TlsInfoExtractor.extract_alpn_protocol(socket)
        cert = TlsInfoExtractor.extract_server_cert_info(socket)
        {Map.put(tls, :alpn_protocol, alpn), cert}
      else
        {%{}, %{}}
      end

    {max_streams, initial_window_size} =
      if protocol == "HTTP/2" do
        {
          Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams),
          Mint.HTTP2.get_server_setting(conn, :initial_window_size)
        }
      else
        {nil, nil}
      end

    ConnectionRecorder.record_outbound_open(
      Map.merge(tls_info, cert_info)
      |> Map.merge(%{
        pool_type: :http2,
        host: host,
        port: port,
        connection_type: scheme,
        tenant_id: tenant_id,
        handshake_duration_us: handshake_duration_us,
        max_concurrent_streams: max_streams,
        initial_window_size: initial_window_size
      })
    )
  end

  defp maybe_record_outbound_close(nil, _reason), do: :ok

  defp maybe_record_outbound_close(id, reason) when is_binary(id),
    do: maybe_record_outbound_close(id, reason, %{})

  defp maybe_record_outbound_close(nil, _reason, _stats), do: :ok

  defp maybe_record_outbound_close(id, reason, stats) do
    ConnectionRecorder.record_outbound_close(id, reason, stats)
  end
end
