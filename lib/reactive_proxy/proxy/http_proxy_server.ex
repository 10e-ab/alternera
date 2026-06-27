defmodule ReactiveProxy.Proxy.HttpProxyServer do
  @moduledoc """
  HTTP/HTTPS proxy server with SSL termination support using GenServer and :gen_tcp.
  """

  use GenServer
  require Logger
  alias ReactiveProxy.Proxy.AcceptWorkerSupervisor
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.AuthRateLimiter
  alias ReactiveProxy.Proxy.CertificateError
  alias ReactiveProxy.Proxy.CertificateErrorRecorder
  alias ReactiveProxy.Proxy.ConnectionAdmission
  alias ReactiveProxy.Proxy.ConnectionProtocolDetector
  alias ReactiveProxy.Proxy.ConnectionRecorder
  alias ReactiveProxy.Proxy.ConnectionTracker
  alias ReactiveProxy.Proxy.Http2Handler
  alias ReactiveProxy.Proxy.HTTPError
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Proxy.SsrfProtection
  alias ReactiveProxy.Proxy.TlsHandshakeParser
  alias ReactiveProxy.Proxy.TlsInfoExtractor
  alias ReactiveProxy.RateLimiting.RateLimitChecker
  alias ReactiveProxy.RoutingRules.RuleEvaluator
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.Testing.TestExecutor
  alias ReactiveProxy.Testing.TestMatcher

  # These defaults match config.exs :proxy_defaults and are only used as
  # last-resort fallbacks when no config is present (e.g. in tests).
  # In production, values come from Defaults which reads :proxy_defaults.
  # Streaming threshold: only stream request bodies >= configured threshold
  # Smaller bodies are buffered in memory to ensure redaction works
  # Larger bodies use streaming for memory efficiency (redaction limited for file-stored bodies)
  # Chunked encoding is always streamed regardless of size
  # Trade-off: Performance/stability prioritized over complete redaction for large payloads
  defp streaming_threshold do
    :persistent_term.get(
      {__MODULE__, :streaming_threshold},
      Defaults.body_inline_threshold_bytes()
    )
  end

  # Helper to get inbound timeout configuration (client -> proxy)
  # Precedence: :inbound (env var overrides) -> :proxy_defaults (config.exs)
  defp get_inbound_timeout(key, default) do
    inbound_config = Application.get_env(:reactive_proxy, :inbound, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    # Map inbound keys to proxy_defaults keys (prefixed with inbound_)
    defaults_key = :"inbound_#{key}"

    Keyword.get(inbound_config, key, Keyword.get(proxy_defaults, defaults_key, default))
  end

  # Helper to get outbound timeout configuration (proxy -> upstream)
  # Precedence: :outbound (env var overrides) -> :proxy_defaults (config.exs)
  defp get_outbound_timeout(key, default) do
    outbound_config = Application.get_env(:reactive_proxy, :outbound, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    # Map outbound keys to proxy_defaults keys (prefixed with outbound_)
    defaults_key = :"outbound_#{key}"

    Keyword.get(outbound_config, key, Keyword.get(proxy_defaults, defaults_key, default))
  end

  # Helper to get security configuration (pre-auth flood protection)
  # Precedence: :proxy (env var overrides) -> :proxy_defaults (config.exs)
  defp get_security_config(key, default) do
    proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

    Keyword.get(proxy_config, key, Keyword.get(proxy_defaults, key, default))
  end

  # Client API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Child spec with a shutdown timeout large enough for `terminate/2` to complete
  its full graceful-shutdown drain. Without this override, the default worker
  shutdown of 5000ms causes the parent supervisor to `:brutal_kill` this
  GenServer mid-drain when `shutdown_drain_seconds` exceeds ~5 seconds.
  """
  def child_spec(opts) do
    drain_ms = Defaults.shutdown_drain_seconds() * 1_000
    # Buffer for phase-3 socket nudges, phase-5 force-kill, late-registration
    # polling, logging, and telemetry on top of the main drain window.
    shutdown_ms = drain_ms + 3_000

    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: shutdown_ms
    }
  end

  def get_status do
    GenServer.call(__MODULE__, :status)
  end

  # Server Implementation

  @impl true
  def init(opts) do
    # CRITICAL: without this, the supervisor's :shutdown exit signal kills us
    # instantly and terminate/2 never runs — the entire graceful shutdown
    # (GOAWAY, Close frames, drain, force-kill) becomes dead code.
    Process.flag(:trap_exit, true)

    port = Keyword.get(opts, :port, Defaults.server_port())
    backlog = Keyword.get(opts, :backlog, Defaults.server_backlog())
    max_connections = Keyword.get(opts, :max_connections, Defaults.server_max_connections())
    accept_workers = Keyword.get(opts, :accept_workers, Defaults.server_accept_workers())

    # Cache config values in persistent_term for zero-cost reads on hot paths
    :persistent_term.put(
      {__MODULE__, :streaming_threshold},
      Defaults.body_inline_threshold_bytes()
    )

    :persistent_term.put(
      {ReactiveProxy.Proxy.HttpExchangeRecorder, :body_preview_size},
      Defaults.body_preview_size()
    )

    :persistent_term.put(
      {ReactiveProxyWeb.Plugs.CachedApiKeyAuth, :ttl_ms},
      Defaults.api_key_cache_ttl_ms()
    )

    # Reset the shutdown flag in case the supervisor is restarting us after a
    # previous graceful shutdown left it set.
    :persistent_term.put({__MODULE__, :shutting_down}, false)

    case :gen_tcp.listen(port, [
           :binary,
           # Explicitly bind to all interfaces
           {:ip, {0, 0, 0, 0}},
           active: false,
           reuseaddr: true,
           packet: :http_bin,
           backlog: backlog,
           # Performance tuning
           # 256KB send buffer
           sndbuf: 256 * 1024,
           # 256KB receive buffer
           recbuf: 256 * 1024,
           # Disable Nagle's algorithm
           nodelay: true,
           # Enable TCP keepalive for client connections
           keepalive: true
         ]) do
      {:ok, listen_socket} ->
        # Resolve the actual bound port. When the caller passes port: 0 the OS
        # assigns an ephemeral one; we want `state.port` to reflect reality so
        # callers of `:status` can discover it.
        actual_port =
          case :inet.port(listen_socket) do
            {:ok, p} -> p
            _ -> port
          end

        # Publish the actual bound port so in-process callers (the replay /
        # probe executors that loop back through the proxy) can discover it
        # without re-reading config — which would be wrong under `port: 0`
        # ephemeral binding or a runtime override.
        :persistent_term.put({__MODULE__, :bound_port}, actual_port)

        Logger.info(
          "🚀 HTTP Proxy server listening on port #{actual_port} (will accept connections shortly)"
        )

        Logger.info(
          "Configuration: backlog=#{backlog}, max_connections=#{max_connections}, workers=#{accept_workers}"
        )

        # Initialize connection tracking
        ConnectionTracker.init_table()

        state = %{
          port: actual_port,
          listen_socket: listen_socket,
          max_connections: max_connections,
          active_connections: 0,
          accept_workers: accept_workers
        }

        # Use handle_continue to defer accept worker spawn until after
        # all dependencies in the supervision tree have initialized.
        # This prevents race conditions where workers try to access
        # Repo, SettingsCache, or Endpoint before they're ready.
        {:ok, state, {:continue, :start_accepting}}

      {:error, reason} ->
        Logger.error("Failed to start proxy server: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:start_accepting, state) do
    Logger.info("Dependencies ready, starting to accept proxy connections")

    # Start connection cleanup timer
    schedule_connection_cleanup()

    # Start accept workers via DynamicSupervisor
    # Workers are properly supervised and will restart on crash
    case AcceptWorkerSupervisor.start_workers(
           state.listen_socket,
           state.max_connections,
           state.accept_workers
         ) do
      {:ok, _pids} ->
        Logger.info("Accept workers started successfully via DynamicSupervisor")

      {:error, reason} ->
        Logger.error("Failed to start accept workers: #{inspect(reason)}")
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, %{port: port} = state) do
    {:reply,
     %{
       port: port,
       status: :running,
       active_connections: ConnectionTracker.count(),
       max_connections: Map.get(state, :max_connections, Defaults.server_max_connections())
     }, state}
  end

  @impl true
  def handle_info(:cleanup_connections, state) do
    cleanup_stale_connections()
    schedule_connection_cleanup()
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # Clean up any connections associated with dead processes
    ConnectionTracker.cleanup_by_pid(pid)
    {:noreply, state}
  end

  # With trap_exit enabled (required for terminate/2 to run on supervisor
  # shutdown), linked process exits arrive here as messages instead of killing
  # us. HttpProxyServer doesn't directly link to child processes — AcceptWorkers
  # are under their own DynamicSupervisor — but this catch-all prevents any
  # stray EXIT messages from accumulating in the mailbox. Log at debug level
  # so unexpected links are visible rather than silently swallowed.
  @impl true
  def handle_info({:EXIT, pid, reason}, state) do
    Logger.debug("[HttpProxyServer] Received EXIT from #{inspect(pid)}: #{inspect(reason)}")
    {:noreply, state}
  end

  @impl true
  def terminate(reason, %{listen_socket: listen_socket, port: port}) do
    Logger.info(
      "[proxy-shutdown] HttpProxyServer on port #{port} terminating (reason=#{inspect(reason)}) — beginning graceful shutdown"
    )

    graceful_shutdown(listen_socket, port)
    :ok
  end

  # Second clause — no @impl here; @impl on the first clause covers the
  # entire function (Elixir applies @impl per-function, not per-clause).
  def terminate(reason, state) do
    Logger.warning(
      "[proxy-shutdown] HttpProxyServer terminating without listen socket (reason=#{inspect(reason)}, state_keys=#{inspect(Map.keys(state))})"
    )

    # init/1 may have failed before the listen socket was created. Best effort:
    # still try to drain any active connections that somehow exist.
    graceful_shutdown(nil, nil)
    :ok
  end

  # Coordinated graceful shutdown for all connection types.
  #
  # 1. Stop accepting new connections by closing the listen socket. AcceptWorker
  #    processes see :closed from :gen_tcp.accept and exit themselves.
  # 2. Set the persistent_term :shutting_down flag so any HTTP/1.1 / HTTPS
  #    keep-alive loops bail before reading the next request.
  # 3. Hand off to ConnectionTracker.shutdown_all/1, which runs a multi-phase
  #    drain: gentle signals (HTTP/2 GOAWAY, WebSocket Close), soft wait for
  #    mid-request HTTP/1 handlers to finish, socket nudging for idle HTTP/1
  #    handlers, hard wait, then force-kill survivors.
  defp graceful_shutdown(listen_socket, port) do
    port_str = if port, do: " on port #{port}", else: ""

    if listen_socket do
      Logger.info(
        "[proxy-shutdown] closing listen socket#{port_str} — no new connections accepted"
      )

      :gen_tcp.close(listen_socket)
    end

    :persistent_term.put({__MODULE__, :shutting_down}, true)

    Logger.info(
      "[proxy-shutdown] :shutting_down flag set — HTTP/1.1 / HTTPS keep-alive loops will bail before next request"
    )

    drain_timeout_ms = Defaults.shutdown_drain_seconds() * 1_000
    active = ConnectionTracker.count()
    counts_by_type = ConnectionTracker.counts_by_type()

    Logger.info(
      "[proxy-shutdown] #{active} active connections#{port_str} — starting drain (budget=#{drain_timeout_ms}ms) — breakdown: #{inspect(counts_by_type)}"
    )

    :telemetry.execute(
      [:reactive_proxy, :shutdown, :start],
      %{active_connections: active},
      %{
        drain_timeout_ms: drain_timeout_ms,
        port: port,
        counts_by_type: counts_by_type
      }
    )

    started_at = System.monotonic_time(:millisecond)
    result = ConnectionTracker.shutdown_all(drain_timeout_ms)
    duration_ms = System.monotonic_time(:millisecond) - started_at

    result_log =
      "drained=#{result.drained} killed=#{result.killed} total=#{result.total} " <>
        "duration=#{duration_ms}ms drained_by_type=#{inspect(result.drained_by_type)} " <>
        "killed_by_type=#{inspect(result.killed_by_type)}"

    if result.killed > 0 do
      Logger.warning("[proxy-shutdown] complete with force-kills — #{result_log}")
    else
      Logger.info("[proxy-shutdown] complete cleanly — #{result_log}")
    end

    :telemetry.execute(
      [:reactive_proxy, :shutdown, :complete],
      %{
        duration: duration_ms,
        drained: result.drained,
        killed: result.killed,
        total: result.total
      },
      %{
        port: port,
        drain_timeout_ms: drain_timeout_ms,
        drained_by_type: result.drained_by_type,
        killed_by_type: result.killed_by_type
      }
    )

    :ok
  end

  # Private Functions

  defp schedule_connection_cleanup do
    # Run cleanup every 30 seconds
    Process.send_after(self(), :cleanup_connections, 30_000)
  end

  defp cleanup_stale_connections do
    ConnectionTracker.cleanup_stale()
  end

  @doc """
  Handle a new client connection. Called from AcceptWorker.

  This function is called by AcceptWorker processes after accepting a connection.
  It detects the protocol, authenticates the client, and routes the request.

  The optional admission_token is used to track concurrent handshakes
  and is released after protocol detection completes.
  """
  def handle_connection(socket, connection_id, admission_token \\ nil) do
    # Reset socket options after accept to ensure clean state
    case :inet.setopts(socket, [{:packet, :raw}, {:active, false}, {:mode, :binary}]) do
      :ok ->
        real_client_ip = resolve_client_ip(socket)

        # Per-IP connection limiting (pre-auth flood protection)
        case ConnectionAdmission.request_admission_for_ip(real_client_ip) do
          :ok ->
            # IP admitted, continue with protocol detection
            result = ConnectionProtocolDetector.detect_protocol(socket, connection_id)
            release_admission_token(admission_token)
            handle_protocol_result(result, socket, connection_id, real_client_ip)

          {:error, :ip_limit_exceeded} ->
            # Too many connections from this IP - reject immediately
            release_admission_token(admission_token)
            Logger.warning("Connection rejected: per-IP limit exceeded for #{real_client_ip}")

            send_error_response(
              socket,
              503,
              "Service Unavailable - Too many connections from your IP"
            )

            close_socket(socket)
        end

      {:error, reason} ->
        release_admission_token(admission_token)
        Logger.error("Failed to set socket options: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp resolve_client_ip(socket) do
    if Application.get_env(:reactive_proxy, :proxy_protocol_enabled, false) do
      case read_proxy_protocol_header(socket) do
        {:ok, client_ip} ->
          Logger.info("PROXY protocol: Real client IP is #{client_ip}")
          client_ip

        {:error, reason} ->
          Logger.warning("PROXY protocol error: #{inspect(reason)}, using socket IP")
          get_client_ip(socket)
      end
    else
      get_client_ip(socket)
    end
  end

  defp release_admission_token(nil), do: :ok
  defp release_admission_token(token), do: ConnectionAdmission.release_handshake(token)

  defp handle_protocol_result({:ok, :http2_cleartext, initial_data}, socket, conn_id, client_ip) do
    handle_http2_connection(socket, initial_data, conn_id, client_ip)
  end

  defp handle_protocol_result({:ok, :tls, _initial_data}, socket, _conn_id, _client_ip) do
    Logger.warning("Direct TLS connections not yet supported")

    :telemetry.execute(
      [:reactive_proxy, :connection, :closed],
      %{count: 1},
      %{reason: :direct_tls_not_supported}
    )

    send_to_socket(
      socket,
      "HTTP/1.1 400 Bad Request\r\n\r\nDirect TLS connections not supported. Use HTTP CONNECT method.\r\n"
    )

    close_socket(socket)
  end

  defp handle_protocol_result({:ok, :http1, initial_data}, socket, conn_id, client_ip) do
    handle_http1_connection(socket, initial_data, conn_id, client_ip)
  end

  defp handle_protocol_result({:error, reason}, socket, _conn_id, _client_ip) do
    :telemetry.execute(
      [:reactive_proxy, :connection, :closed],
      %{count: 1},
      %{reason: :protocol_detection_failed, error: reason}
    )

    Logger.warning("Protocol detection failed: #{inspect(reason)}")
    :gen_tcp.close(socket)
  end

  defp handle_http2_connection(socket, initial_data, connection_id, client_ip) do
    Logger.info("HTTP/2 cleartext connection detected")
    ConnectionTracker.set_type(connection_id, :http2)

    # Validate the HTTP/2 preface
    case ConnectionProtocolDetector.validate_http2_preface(
           socket,
           initial_data
         ) do
      {:ok, remaining_data} ->
        # T044 dispatch: route through PathSelector. For h2c prior-knowledge,
        # IP-based auth gives us a tenant_id which lets PathSelector decide
        # whether byte-faithful applies. We DO NOT propagate the authenticated
        # auth_info into the legacy handler — h2c expects auth_info == %{}
        # so its first-HEADERS auth flow runs (Http2Handler line 1394).
        tenant_id =
          case ReactiveProxy.Proxy.Authenticator.authenticate(%{}, client_ip) do
            {:ok, _uid, %{tenant_id: tid}} -> tid
            _ -> nil
          end

        if tenant_id != nil and
             not MapSet.member?(
               Settings.get_allowed_inbound_protocols_set(tenant_id),
               :h2c
             ) do
          # Tenant doesn't allow h2c inbound. Send GOAWAY with
          # HTTP_1_1_REQUIRED (0xb) so well-behaved clients fall back
          # to HTTP/1.1, then close. Mirrors the H1-side gate in
          # `do_maybe_dispatch_streaming/3` and the WS
          # `reject_websocket_upgrade` semantics.
          Logger.warning(
            "Protocol not allowed: tenant=#{tenant_id} protocol=h2c " <>
              "client_ip=#{client_ip}"
          )

          send_h2_goaway_close(socket)
        else
          Http2Handler.dispatch_streaming_or_handle(
            socket,
            tenant_id,
            protocol: :http2_prior_knowledge,
            remaining_data: remaining_data,
            connection_id: connection_id,
            client_ip: client_ip,
            user_id: nil,
            auth_info: %{},
            socket_type: :gen_tcp,
            settings_sent: false
          )
        end

      {:error, reason} ->
        Logger.error("Invalid HTTP/2 preface: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp handle_http1_connection(socket, initial_data, connection_id, real_client_ip) do
    # Check the shutdown flag BEFORE registering in ConnectionTracker to avoid
    # wasted set_type/set_shutdown_target calls and stale ETS entries when the
    # handler bails immediately. The accept_worker's `after` block still calls
    # unregister, so entries are cleaned either way, but this is cleaner.
    if shutting_down?() do
      Logger.info(
        "[proxy-shutdown] rejecting fresh HTTP/1.1 connection from #{real_client_ip} with 503 — proxy shutting down"
      )

      send_error_response(socket, 503, "Service Unavailable - Proxy shutting down")
      :gen_tcp.close(socket)
    else
      ConnectionTracker.set_type(connection_id, :http)

      # Register the socket as the shutdown target so the drain coordinator can
      # nudge idle handlers parked in :gen_tcp.recv after the soft drain window.
      ConnectionTracker.set_shutdown_target(connection_id, {:sync_socket, socket, :gen_tcp})

      do_handle_http1_connection(socket, initial_data, connection_id, real_client_ip)
    end
  end

  defp do_handle_http1_connection(socket, initial_data, connection_id, real_client_ip) do
    # Plain HTTP/1.1 is served by the streaming substrate. `:continue` routes to
    # the shared parse front door, which after feature 024 handles only CONNECT/
    # MITM tunnel establishment (legacy parse-reserialize forwarding is gone). A
    # non-CONNECT request that still reaches it — e.g. a fragmented
    # Proxy-Authorization head that auth couldn't resolve yet — is refused there.
    case maybe_dispatch_streaming(socket, initial_data, real_client_ip) do
      :handled ->
        :ok

      :continue ->
        do_handle_http1_connection_parse(socket, initial_data, connection_id, real_client_ip)
    end
  end

  defp maybe_dispatch_streaming(socket, initial_data, real_client_ip) do
    # CONNECT requests are HTTPS tunnel-establishment and require MITM/tunnel
    # handling; the byte-faithful path forwards plain HTTP/1.1 only.
    if connect_request?(initial_data) do
      :continue
    else
      do_maybe_dispatch_streaming(socket, initial_data, real_client_ip)
    end
  end

  defp connect_request?(<<"CONNECT ", _::binary>>), do: true
  defp connect_request?(_), do: false

  # Resolve tenant_id for streaming dispatch. IP-only first; if that yields
  # nothing, parse the request head from `initial_data` and retry with headers
  # (covers Proxy-Authorization tenants). A partial-head case returns
  # `:incomplete` (the full head wasn't present yet).
  @doc false
  # Resolve the tenant for streaming dispatch and classify the outcome. Three
  # results:
  #   * `{tenant_id, user_id, info}` — authenticated.
  #   * `:unauthenticated` — the FULL request head was present and no tenant
  #     resolved. Definitive: safe to reject with 407 at the front door.
  #   * `:incomplete` — the head wasn't fully present in `initial_data`, so a
  #     `Proxy-Authorization` tenant could not be read yet (IP-only auth also
  #     missed). NOT definitive — a valid header-authed tenant may still be in
  #     the unread bytes, so callers MUST NOT 407 this case.
  # Exposed for unit testing.
  def authenticate_for_streaming(initial_data, real_client_ip) do
    # Try IP-only first; on miss, peek headers from `initial_data` and retry.
    # `Authenticator.authenticate/2` expects a header map (not a list), and
    # `verify_both_auth` is invoked even on IP hits to validate any present
    # `Proxy-Authorization` header against the bound user — so peeking
    # headers up-front is the right shape for both `:ip`-only and `:both`-
    # mode tenants.
    case peek_request_headers(initial_data) do
      {:ok, headers} ->
        case ReactiveProxy.Proxy.Authenticator.authenticate(headers, real_client_ip) do
          {:ok, user_id, %{tenant_id: tenant_id} = info} ->
            {tenant_id, user_id, info}

          _ ->
            :unauthenticated
        end

      :incomplete ->
        case ReactiveProxy.Proxy.Authenticator.authenticate(%{}, real_client_ip) do
          {:ok, user_id, %{tenant_id: tenant_id} = info} ->
            {tenant_id, user_id, info}

          _ ->
            :incomplete
        end

      {:error, _reason} = error ->
        # Head exceeded the security limits (too many / oversized headers) —
        # surface it so the dispatcher can refuse with 431 before auth.
        error
    end
  end

  @doc """
  The proxy's actual bound listen port.

  Published to `:persistent_term` at listener init, so it reflects the real
  port even under `port: 0` ephemeral binding or a runtime override. Falls
  back to the configured default when the server hasn't started yet (e.g.
  called before init in a test). Used by in-process callers that loop back
  through the proxy (replay / probe executors).
  """
  @spec bound_port() :: :inet.port_number()
  def bound_port do
    :persistent_term.get({__MODULE__, :bound_port}, Defaults.server_port())
  end

  @doc false
  # Exposed for unit testing. Returns `{:ok, headers_map}` when the head is
  # complete in `initial_data`, `:incomplete` when more bytes are needed, or
  # `{:error, :too_many_headers | :header_too_large}` when the head exceeds the
  # configured security limits (header-bomb protection — the streaming front
  # door's analog of the legacy `read_headers_acc` cap, restored so an oversized
  # head is refused with 431 rather than parsed and auth-rejected). Header keys
  # are downcased so callers can do `Map.get(headers, "proxy-authorization")`
  # regardless of how the client cased the original header.
  def peek_request_headers(initial_data) do
    parser = ReactiveProxy.Proxy.Streaming.Http1RequestParser.new()

    case ReactiveProxy.Proxy.Streaming.Http1RequestParser.feed(parser, initial_data) do
      {:complete, %{headers: headers}, _rest} ->
        max_count = get_security_config(:max_header_count, 100)
        max_size = get_security_config(:max_header_size_bytes, 8192)

        cond do
          length(headers) > max_count ->
            {:error, :too_many_headers}

          Enum.any?(headers, fn {k, v} -> byte_size(k) + byte_size(v) > max_size end) ->
            {:error, :header_too_large}

          true ->
            {:ok, Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)}
        end

      _ ->
        :incomplete
    end
  end

  defp do_maybe_dispatch_streaming(socket, initial_data, real_client_ip) do
    # Try IP-only auth first (fast path for IP-bound tenants). If that fails,
    # peek the request headers from initial_data and retry — this catches
    # tenants identified by Proxy-Authorization without forcing every IP-auth
    # connection to parse a request head.
    case authenticate_for_streaming(initial_data, real_client_ip) do
      {:error, reason} when reason in [:too_many_headers, :header_too_large] ->
        # Header-bomb protection: the request head exceeded the configured
        # header count/size limits. Refuse with 431 before doing any auth or
        # forwarding work (restores the legacy `read_headers_acc` cap).
        send_error_response(
          socket,
          431,
          "Request Header Fields Too Large"
        )

        close_socket(socket)
        :handled

      :unauthenticated ->
        # Full request head present and no tenant resolves — definitively
        # unauthenticated. Mirror `process_request`'s auth-rate-limit handling:
        # an IP already over the failure threshold is refused with 429, all
        # other unauthenticated requests record a failure and get 407. Without
        # the `blocked?/1` check the front door could only ever return 407, so a
        # brute-force source was never rate-limited (Stage 1, Route 2b).
        if AuthRateLimiter.blocked?(real_client_ip) do
          send_error_response(socket, 429, "Too Many Requests - Please try again later")
        else
          AuthRateLimiter.record_failure(real_client_ip)
          send_to_socket(socket, Authenticator.build_auth_required_response())
        end

        close_socket(socket)
        :handled

      :incomplete ->
        # Route 2a: the request head wasn't fully present in `initial_data`, so a
        # Proxy-Authorization tenant couldn't be resolved (IP auth also missed).
        # Read more of the head from the socket and retry on the streaming path,
        # rather than dropping to a (now-removed) legacy handler. Bounded by the
        # head-size cap so a slow or oversized head can't stall or DoS.
        case read_more_request_head(socket, initial_data) do
          {:ok, more_data} ->
            :telemetry.execute(
              [:reactive_proxy, :streaming, :head_completion],
              %{bytes: byte_size(more_data)},
              %{transport: :tcp}
            )

            do_maybe_dispatch_streaming(socket, more_data, real_client_ip)

          {:error, :head_too_large} ->
            send_error_response(socket, 431, "Request Header Fields Too Large")
            close_socket(socket)
            :handled

          {:error, _reason} ->
            # Client closed or timed out before completing the head.
            close_socket(socket)
            :handled
        end

      {tenant_id, user_id, auth_info} ->
        cond do
          not MapSet.member?(
            Settings.get_allowed_inbound_protocols_set(tenant_id),
            :http1
          ) ->
            Logger.warning(
              "Protocol not allowed: tenant=#{tenant_id} protocol=http1 client_ip=#{real_client_ip}"
            )

            send_error_response(socket, 403, "Protocol not allowed for this tenant")
            close_socket(socket)
            :handled

          not h1_outbound_reachable?(tenant_id) ->
            # Tenant's `allowed_outbound_protocols` permits neither an H1
            # outbound (:http1 / :https1) nor an H2 outbound the H1→H2 bridge
            # could serve (:h2c / :h2 with `bridge_h1_to_h2_setting/1` not
            # :disabled). Symmetric with `compute_alpn_protocols/2` on the TLS
            # side, which advertises http/1.1 for h2-only outbound because the
            # bridge serves it. Fine-grained scheme matching (cleartext → :h2c,
            # TLS → :h2) is the forwarder's job: `H1PoolForwarder.forward/2`
            # runs `BridgePolicy.check_outbound_policy/3` per request and 403s
            # mismatches there. Reject 403 here only when NO outbound could
            # ever serve, so callers get a clear policy refusal instead of a
            # 502/404 from a forced upstream attempt. Mirrors
            # `BridgePolicy.check_outbound_policy/3` (`:protocol_not_allowed`)
            # which `HttpProxyServer.determine_error_status/1` maps to 403.
            outbound = Settings.get_allowed_outbound_protocols_set(tenant_id)

            Logger.warning(
              "Outbound protocol not allowed: tenant=#{tenant_id} protocol=http1 " <>
                "allowed=#{inspect(MapSet.to_list(outbound))}"
            )

            send_error_response(
              socket,
              403,
              "Outbound protocol not allowed for this tenant"
            )

            close_socket(socket)
            :handled

          true ->
            dispatch_after_inbound_check(
              socket,
              initial_data,
              real_client_ip,
              tenant_id,
              user_id,
              auth_info
            )
        end
    end
  end

  # H1 inbound traffic is dispatchable when EITHER an H1 outbound variant is
  # allowed OR the H1→H2 bridge could serve it (an H2 outbound variant is
  # allowed and the tenant hasn't disabled the bridge). `bridge_h1_to_h2_setting/1`
  # is the forwarder's own resolution of the tenant flag — call it rather than
  # re-deriving so the gate and `H1PoolForwarder.forward/2`'s auto-engage
  # condition #3 (h1_outbound_disallowed? → bridge) share one source of truth.
  defp h1_outbound_reachable?(tenant_id) do
    set = Settings.get_allowed_outbound_protocols_set(tenant_id)

    h1_allowed? = MapSet.member?(set, :http1) or MapSet.member?(set, :https1)

    bridgeable? =
      (MapSet.member?(set, :h2c) or MapSet.member?(set, :h2)) and
        ReactiveProxy.Proxy.Streaming.H1PoolForwarder.bridge_h1_to_h2_setting(tenant_id) !=
          :disabled

    h1_allowed? or bridgeable?
  end

  # Send an empty SETTINGS frame, then GOAWAY with HTTP_1_1_REQUIRED
  # (RFC 7540 §7), then close. Lets a well-behaved h2c client (e.g.
  # `Mint.HTTP2`) cleanly distinguish "protocol refused" from
  # "connection reset". The SETTINGS is the H2 handshake the client
  # is waiting for after sending its preface; without it some clients
  # block on the connect handshake before noticing the GOAWAY.
  defp send_h2_goaway_close(socket) do
    settings_frame = <<0::24, 0x4::8, 0x0::8, 0::1, 0::31>>
    # HTTP_1_1_REQUIRED is 0x0D (RFC 7540 §7/§11.4), NOT 0x0B (which is
    # ENHANCE_YOUR_CALM). Compliant clients (Mint, curl ≥7.66) retry over
    # HTTP/1.1 only on 0x0D. Matches `H2HolderCodec`'s @h2_http1_1_required.
    goaway_payload = <<0::1, 0::31, 0x0D::32>>

    goaway_frame =
      <<byte_size(goaway_payload)::24, 0x7::8, 0::8, 0::1, 0::31, goaway_payload::binary>>

    _ = :gen_tcp.send(socket, settings_frame <> goaway_frame)
    :gen_tcp.close(socket)
  end

  # Upper bound on the request head we will buffer while completing a
  # fragmented head for auth (Route 2a). Matches the parse front door's cap; a
  # head that exceeds it without completing is refused with 431.
  @max_request_head_bytes 65_536

  # Route 2a: read one more chunk of the request head from the socket so auth can
  # resolve a Proxy-Authorization tenant whose header spanned multiple TCP
  # segments. Bounded by `@max_request_head_bytes`. Mirrors the parse front
  # door's raw recv; `:gen_tcp.recv(socket, 0, _)` blocks for at least one byte
  # or a timeout, so the caller's retry loop always makes progress or terminates.
  defp read_more_request_head(socket, buffer) do
    if byte_size(buffer) >= @max_request_head_bytes do
      {:error, :head_too_large}
    else
      :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
      timeout = get_inbound_timeout(:initial_request_timeout_ms, 30_000)

      case :gen_tcp.recv(socket, 0, timeout) do
        {:ok, more} -> {:ok, buffer <> more}
        {:error, _reason} = error -> error
      end
    end
  end

  defp dispatch_after_inbound_check(
         socket,
         initial_data,
         real_client_ip,
         tenant_id,
         user_id,
         auth_info
       ) do
    case ReactiveProxy.Proxy.Streaming.PathSelector.select_streaming(:http1, tenant_id, []) do
      {:streaming, decision} ->
        Logger.debug(
          "[streaming] dispatching HTTP/1.1 connection from #{real_client_ip} (tenant=#{tenant_id})"
        )

        # Record the inbound TCP connection here if it hasn't been
        # recorded already. Auth happens at dispatch time and the
        # parse-reserialize handler records inbound from
        # `handle_http_request`, but the byte-faithful / streaming
        # path bypasses that handler entirely. Without this call,
        # http_exchange.inbound_connection_id stays nil for every
        # streaming-path exchange (FR-033a).
        inbound_connection_id =
          Map.get(auth_info, :inbound_connection_id) ||
            record_inbound_for_streaming(socket, real_client_ip, tenant_id, auth_info)

        streaming_auth_info =
          auth_info
          |> Map.take([
            :method,
            :ip,
            :tenant_id,
            :display_name,
            # Per-proxy-user dispatch overrides. Without these the BFF
            # rule engine never sees the user's pinned rule_version
            # (ProxyUserRuleVersionTest), and the mock/spy version
            # selection collapses to whatever the tenant has active.
            :rule_version,
            :mock_version,
            :spy_version,
            # Internal-token replays may opt out of being recorded; the flag
            # rides into the codec's recording ctx.
            :record_exchange
          ])
          |> Map.put(:proxy_user_id, user_id)
          |> Map.put(:inbound_connection_id, inbound_connection_id)

        ctx = %{
          decision: {:streaming, decision},
          tenant_id: tenant_id,
          client_ip: real_client_ip,
          auth_info: streaming_auth_info,
          inbound_connection_id: inbound_connection_id
        }

        _result =
          ReactiveProxy.Proxy.Streaming.Forwarder.handle_connection(
            socket,
            ctx,
            initial_data: initial_data
          )

        # The streaming Forwarder owns the connection end-to-end; it no longer
        # produces a `{:fallback, _}` handoff (legacy parse-reserialize was
        # removed in feature 024). Close the inbound and we're done.
        close_socket(socket)
        :handled

      :legacy ->
        # Defensive: PathSelector never returns `:legacy` for `:http1` inbound
        # (h2c rides streaming via H2cUpgrade; protocol_mismatch is bridged).
        # Legacy forwarding is removed, so refuse rather than fall through.
        Logger.warning(
          "[legacy-removed] unexpected :legacy path decision (tenant=#{tenant_id}) — refusing 502"
        )

        send_error_response(socket, 502, "Bad Gateway")
        close_socket(socket)
        :handled
    end
  end

  # `inbound_connection_id` is non-nil only on the `{:fallback, raw_bytes, id}`
  # handoff from the streaming dispatch path, which has already recorded the
  # inbound connection. It's threaded into `request_data.auth_info` so
  # `maybe_record_plain_http_connection/3` reuses the existing row instead of
  # recording a duplicate for the same TCP connection.
  defp do_handle_http1_connection_parse(
         socket,
         initial_data,
         connection_id,
         real_client_ip,
         inbound_connection_id \\ nil
       ) do
    # First, set to http_bin for HTTP parsing
    # Increase packet size limit for long URIs (WebSocket requests with many query params)
    :ok = :inet.setopts(socket, [{:packet, :http_bin}, {:packet_size, 65_536}, {:active, false}])

    Logger.debug("New HTTP/1.1 connection from #{real_client_ip}")

    # Set socket timeouts
    connection_timeout = get_inbound_timeout(:idle_timeout_ms, 600_000)
    :ok = :inet.setopts(socket, [{:send_timeout, connection_timeout}])

    # Parse request line and headers ONLY (body reading deferred until after authentication)
    # This allows us to authenticate using Proxy-Authorization header while still having
    # tenant context when reading the body for file storage decisions
    case parse_request_from_data(initial_data, socket, connection_id, real_client_ip) do
      {:ok, request_data} ->
        # Thread the streaming-recorded inbound id (fallback handoff only) so
        # `maybe_record_plain_http_connection/3` finds it under
        # `auth_info.inbound_connection_id` and doesn't record a second row.
        request_data =
          if inbound_connection_id do
            Map.update(
              request_data,
              :auth_info,
              %{inbound_connection_id: inbound_connection_id},
              &Map.put(&1, :inbound_connection_id, inbound_connection_id)
            )
          else
            request_data
          end

        # Add client_protocol to request data
        request_data_with_protocol = Map.put(request_data, :client_protocol, "HTTP/1.1")

        Logger.debug("Parsed request: #{inspect(request_data_with_protocol, pretty: true)}")

        process_request(socket, request_data_with_protocol, connection_id)

      {:error, :timeout} ->
        Logger.warning(
          "Initial request timeout (#{get_inbound_timeout(:initial_request_timeout_ms, 30_000)}ms)"
        )

        send_error_response(
          socket,
          408,
          "Request Timeout - Client took too long to send initial request"
        )

        :gen_tcp.close(socket)

      {:error, :etimedout} ->
        # Handle timeout from recv operations
        Logger.warning("Request body timeout")

        send_error_response(
          socket,
          408,
          "Request Timeout - Client took too long to send request body"
        )

        :gen_tcp.close(socket)

      {:error, :too_many_headers} ->
        Logger.warning("Request rejected: too many headers")

        send_error_response(
          socket,
          431,
          "Request Header Fields Too Large - Too many headers"
        )

        :gen_tcp.close(socket)

      {:error, :header_too_large} ->
        Logger.warning("Request rejected: header value too large")

        send_error_response(
          socket,
          431,
          "Request Header Fields Too Large - Header value exceeds size limit"
        )

        :gen_tcp.close(socket)

      {:error, reason} ->
        Logger.error("Failed to parse request: #{inspect(reason)}")
        send_error_response(socket, 400, "Bad Request")
        :gen_tcp.close(socket)
    end
  end

  # Parse request from already-read data (after protocol detection)
  defp parse_request_from_data(initial_data, socket, connection_id, client_ip) do
    # Parse the initial data as HTTP/1.1
    # We need to simulate feeding this data to the HTTP parser
    # Since Erlang's packet parsing works on socket reads, we'll need to
    # parse manually or use a different approach

    # If initial_data is empty, read from socket in :http_bin packet mode
    if byte_size(initial_data) == 0 do
      Logger.debug("Initial data empty, reading HTTP request from socket")
      read_http_request_headers_from_socket(socket, connection_id, client_ip)
    else
      # Try to parse the request line from the data
      case parse_http_request_from_binary(initial_data) do
        {:ok, method, uri, version, remaining} ->
          # Now read headers from socket (they might be in remaining data)
          # Body reading is deferred until after authentication
          case read_headers_with_buffer(socket, remaining, connection_id) do
            {:ok, headers, body_buffer} ->
              request_data = %{
                method: method,
                uri: uri,
                version: version,
                headers: headers,
                # Body will be read after authentication
                body: {:deferred, body_buffer},
                client_ip: client_ip
              }

              {:ok, request_data}

            {:error, reason} ->
              Logger.debug("Failed to read headers: #{inspect(reason)}")
              {:error, reason}
          end

        {:error, :incomplete_request} when byte_size(initial_data) < 65_536 ->
          # Protocol detector may have read a partial request line due to TCP
          # fragmentation under load. Read more data from the socket and retry.
          # Socket may be in :http_bin mode (set by handle_http1_connection),
          # so switch to :raw to get binary data for concatenation.
          timeout = get_inbound_timeout(:initial_request_timeout_ms, 30_000)
          :inet.setopts(socket, [{:packet, :raw}])

          case :gen_tcp.recv(socket, 0, timeout) do
            {:ok, more_data} ->
              parse_request_from_data(initial_data <> more_data, socket, connection_id, client_ip)

            {:error, reason} ->
              Logger.debug(
                "Failed to read more data after incomplete request: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, :incomplete_request} ->
          {:error, :incomplete_request}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Read HTTP request headers from socket (body reading deferred until after auth)
  defp read_http_request_headers_from_socket(socket, connection_id, client_ip) do
    timeout = get_inbound_timeout(:initial_request_timeout_ms, 30_000)

    # Increase packet size limit for long URIs (WebSocket requests with many query params)
    :inet.setopts(socket, [{:packet_size, 65_536}])

    # Handle both atom and string methods (keep-alive requests may return strings)
    with {:ok, {:http_request, method, uri, version}} <-
           :gen_tcp.recv(socket, 0, timeout),
         {:ok, headers} <- read_headers(socket, connection_id) do
      method_str = if(is_atom(method), do: Atom.to_string(method), else: method)
      # Body reading is deferred until after authentication
      request_data = %{
        method: method_str,
        uri: uri,
        version: version,
        headers: headers,
        body: {:deferred, ""},
        client_ip: client_ip
      }

      {:ok, request_data}
    else
      {:error, reason} ->
        Logger.debug("Failed to read HTTP request from socket: #{inspect(reason)}")

        {:error, reason}
    end
  end

  # Parse HTTP request line from binary data
  defp parse_http_request_from_binary(data) do
    case String.split(data, "\r\n", parts: 2) do
      [request_line, rest] ->
        case String.split(request_line, " ", parts: 3) do
          [method, uri_str, version] ->
            # Parse the URI
            uri = parse_uri_string(uri_str)
            {:ok, method, uri, version, rest}

          _ ->
            Logger.debug(
              "Invalid request line, got #{length(String.split(request_line, " "))} parts: #{inspect(request_line)}"
            )

            {:error, :invalid_request_line}
        end

      _ ->
        Logger.debug(
          "Incomplete request - data size: #{byte_size(data)} bytes, data: #{inspect(String.slice(data, 0, 100))}"
        )

        {:error, :incomplete_request}
    end
  end

  # Parse URI string into the format expected by the rest of the code
  defp parse_uri_string(uri_str) do
    # This should match the format returned by :http_request parsing
    # For simplicity, returning as string for now
    uri_str
  end

  # Read headers with a buffer of already-read data
  # Returns {:ok, headers, body_buffer} where body_buffer contains any body data already read
  defp read_headers_with_buffer(socket, buffer, connection_id) do
    # Try to parse headers from buffer first
    case parse_headers_from_buffer(buffer) do
      {:ok, headers, remaining_buffer} ->
        # Return the remaining buffer (likely contains body data)
        {:ok, headers, remaining_buffer}

      {:error, reason} ->
        # Header parsing failed (too many headers, header too large, etc.)
        {:error, reason}

      {:need_more_data, _partial_headers} ->
        # Need to read more from socket
        case read_remaining_headers(socket, connection_id) do
          {:ok, headers} -> {:ok, headers, ""}
          error -> error
        end
    end
  end

  defp parse_headers_from_buffer(buffer) do
    max_header_count = get_security_config(:max_header_count, 100)
    max_header_size = get_security_config(:max_header_size_bytes, 8192)

    case String.split(buffer, "\r\n\r\n", parts: 2) do
      [headers_str, rest] ->
        lines = String.split(headers_str, "\r\n")

        case parse_header_lines_with_limits(lines, max_header_count, max_header_size) do
          {:ok, headers} -> {:ok, headers, rest}
          {:error, reason} -> {:error, reason}
        end

      _ ->
        {:need_more_data, buffer}
    end
  end

  defp parse_header_lines_with_limits(lines, max_count, max_size) do
    # Filter out empty lines and count valid headers
    header_lines = Enum.filter(lines, fn line -> String.contains?(line, ": ") end)

    cond do
      length(header_lines) > max_count ->
        {:error, :too_many_headers}

      Enum.any?(header_lines, fn line -> byte_size(line) > max_size end) ->
        {:error, :header_too_large}

      true ->
        headers =
          Enum.reduce(header_lines, %{}, fn line, acc ->
            case String.split(line, ": ", parts: 2) do
              [key, value] ->
                # HTTP/1.1 allows multiple headers with same name
                # Combine them with comma separator per RFC 7230 Section 3.2.2
                case Map.get(acc, key) do
                  nil -> Map.put(acc, key, value)
                  existing -> Map.put(acc, key, existing <> ", " <> value)
                end

              _ ->
                acc
            end
          end)

        {:ok, headers}
    end
  end

  defp read_remaining_headers(socket, connection_id) do
    # Set socket to header reading mode and continue
    # Increase packet size limit for long header values (cookies, auth tokens, etc.)
    :inet.setopts(socket, [{:packet, :httph_bin}, {:packet_size, 65_536}])
    read_headers(socket, connection_id)
  end

  defp read_headers(socket, connection_id) do
    max_header_count = get_security_config(:max_header_count, 100)
    max_header_size = get_security_config(:max_header_size_bytes, 8192)
    read_headers_acc(socket, %{}, connection_id, 0, max_header_count, max_header_size)
  end

  defp read_headers_acc(socket, headers, connection_id, count, max_count, max_size) do
    headers_timeout = get_inbound_timeout(:headers_timeout_ms, 10_000)

    # Check if we've exceeded the header count limit
    if count >= max_count do
      Logger.warning("[Conn #{connection_id}] Too many headers: #{count} >= #{max_count}")
      {:error, :too_many_headers}
    else
      case :gen_tcp.recv(socket, 0, headers_timeout) do
        {:ok, {:http_header, _, field, _, value}} ->
          field_str =
            case field do
              atom when is_atom(atom) -> Atom.to_string(atom)
              binary when is_binary(binary) -> binary
              other -> to_string(other)
            end

          value_str = to_string(value)

          # Check if this individual header is too large
          if byte_size(value_str) > max_size do
            Logger.warning(
              "[Conn #{connection_id}] Header too large: #{field_str} = #{byte_size(value_str)} bytes > #{max_size}"
            )

            {:error, :header_too_large}
          else
            read_headers_acc(
              socket,
              Map.put(headers, field_str, value_str),
              connection_id,
              count + 1,
              max_count,
              max_size
            )
          end

        {:ok, :http_eoh} ->
          {:ok, headers}

        {:ok, {:http_error, data}} ->
          # This can happen if the client sends malformed headers or
          # if we're trying to read HTTP headers from a PROXY protocol stream
          Logger.warning("HTTP parsing error: #{inspect(data)}")
          {:error, {:http_error, data}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp start_streaming_with_collector(
         socket,
         size_or_chunked,
         headers,
         tenant_id,
         request_host,
         buffer \\ ""
       ) do
    Logger.debug(
      "[STREAMING] Starting streaming with body capture - size: #{inspect(size_or_chunked)}"
    )

    # Generate unique record ID for this collection
    record_id = Uniq.UUID.uuid7()

    # Get content type from headers
    content_type = get_content_type(headers)

    # Get tenant's large payload domain configuration
    save_large_payload_domains = get_tenant_large_payload_domains(tenant_id)

    # Get tenant's decompression setting
    decompression_enabled = ReactiveProxy.Settings.get_enable_response_decompression(tenant_id)

    # Get tenant's read timeout for per-chunk streaming (activity-based timeout)
    read_timeout_ms = ReactiveProxy.Settings.get_pool_config(tenant_id).read_timeout_ms

    # Start collector with domain filtering configuration
    collector_opts = [
      content_type: content_type,
      tenant_id: tenant_id,
      request_host: request_host,
      save_large_payload_domains: save_large_payload_domains,
      decompression_enabled: decompression_enabled
    ]

    collector_opts =
      case size_or_chunked do
        size when is_integer(size) ->
          Keyword.put(collector_opts, :content_length, size)

        _ ->
          collector_opts
      end

    collector = ReactiveProxy.StreamingBodyCollector.start_collection(record_id, collector_opts)
    Logger.debug("[STREAMING] Body collector started with domain filtering")

    # If buffer contains pre-read data, add it to the collector now
    # This ensures the bytes are counted in original_size for proper is_truncated calculation
    # NOTE: For chunked encoding, the buffer contains raw chunked framing (size\r\ndata\r\n).
    # Don't add it to the collector here — the tee stream function will add decoded chunks.
    {collector, initial_bytes_read} =
      if byte_size(buffer) > 0 and size_or_chunked != :chunked do
        case ReactiveProxy.StreamingBodyCollector.add_chunk(collector, buffer) do
          {:ok, updated_collector} ->
            Logger.debug("[STREAMING] Added #{byte_size(buffer)} buffer bytes to collector")
            {updated_collector, byte_size(buffer)}

          {:stop_collecting, _reason, partial_collector} ->
            Logger.warning("[STREAMING] Collection stopped while adding buffer")
            {partial_collector, byte_size(buffer)}

          {:error, _reason} ->
            {collector, 0}
        end
      else
        {collector, 0}
      end

    # Create Agent to hold storage result after streaming completes
    {:ok, result_pid} = Agent.start_link(fn -> nil end)
    Logger.debug("[STREAMING] Result Agent started")

    # Return streaming marker with collector, result holder, read timeout, and initial bytes read
    # The generator function will be created later by create_body_stream_function()
    # when the body is actually needed for the upstream request
    {:ok,
     {:stream, size_or_chunked, socket, collector, result_pid, read_timeout_ms,
      initial_bytes_read, buffer}}
  end

  defp get_content_type(headers) do
    Enum.find_value(headers, "application/octet-stream", fn {key, value} ->
      if String.downcase(key) == "content-type" do
        value
      end
    end)
  end

  defp get_content_length(headers) do
    Enum.find_value(headers, nil, fn {key, value} ->
      if String.downcase(key) == "content-length" do
        case Integer.parse(to_string(value)) do
          {length, _} -> length
          :error -> nil
        end
      end
    end)
  end

  defp get_tenant_large_payload_domains(nil), do: []

  defp get_tenant_large_payload_domains(tenant_id) do
    ReactiveProxy.Settings.get_save_large_payload_to_file_domains(tenant_id)
  end

  # Convert streaming body marker to storage result for recording
  # Format: {:stream, size, socket, collector, result_pid, read_timeout_ms, ...} - streaming with capture
  # Returns {body_or_storage_result, original_size} tuple
  # PUBLIC: Called from HttpExchangeRecorder after streaming completes
  def prepare_body_for_recording(
        {:stream, size_or_chunked, _socket, _collector, result_pid, _read_timeout_ms,
         _initial_bytes_read, _buffer}
      ) do
    do_prepare_body_for_recording(size_or_chunked, result_pid)
  end

  # Backwards compatibility for old 6-element tuple format
  def prepare_body_for_recording(
        {:stream, size_or_chunked, _socket, _collector, result_pid, _read_timeout_ms}
      ) do
    do_prepare_body_for_recording(size_or_chunked, result_pid)
  end

  # Fallback for non-streaming bodies (binary, nil, etc.)
  def prepare_body_for_recording(body), do: {body, nil}

  defp do_prepare_body_for_recording(size_or_chunked, result_pid) do
    Logger.debug(
      "[BODY CAPTURE] Retrieving body capture result from Agent - size: #{inspect(size_or_chunked)}"
    )

    # Retrieve storage result from Agent (set by streaming generator at EOF)
    storage_result =
      try do
        result = Agent.get(result_pid, & &1)
        Logger.debug("[BODY CAPTURE] Retrieved result from Agent: #{inspect(result)}")
        result
      rescue
        error ->
          Logger.error("Failed to retrieve streaming body result from Agent: #{inspect(error)}")
          nil
      end

    # Clean up Agent if still alive
    try do
      Agent.stop(result_pid)
    rescue
      _ -> :ok
    end

    case storage_result do
      nil ->
        # Streaming failed or was aborted - this should not happen
        Logger.error(
          "Body capture failed for streaming upload (size: #{inspect(size_or_chunked)})"
        )

        size = if is_integer(size_or_chunked), do: size_or_chunked, else: 0
        # Return empty body with error logged
        {"", size}

      %{} = result ->
        # Successfully captured body content
        {result, Map.get(result, :size, 0)}
    end
  end

  defp process_request(socket, request_data, connection_id) do
    # Start timing from the very beginning of request processing (before auth)
    # This is used for request_complete telemetry to capture full proxy overhead
    process_start_time = System.monotonic_time(:microsecond)

    # Store process_start_time in request_data so it flows through all handlers
    request_data = Map.put(request_data, :process_start_time, process_start_time)

    # Check if IP is blocked due to too many failed auth attempts
    if AuthRateLimiter.blocked?(request_data.client_ip) do
      Logger.warning("Request from blocked IP #{request_data.client_ip} (rate limited)")
      send_error_response(socket, 429, "Too Many Requests - Please try again later")
      close_socket(socket)
    else
      process_request_with_auth(socket, request_data, connection_id)
    end
  end

  defp process_request_with_auth(socket, request_data, connection_id) do
    # Check authentication (pass client IP for IP-based auth)
    case Authenticator.authenticate(
           request_data.headers,
           request_data.client_ip
         ) do
      {:ok, user_id, auth_info} ->
        # Set tenant_id in Logger metadata (shortened to first 8 chars)
        tenant_id = Map.get(auth_info, :tenant_id)
        if tenant_id, do: Logger.metadata(ten_id: String.slice(tenant_id, 0, 8))

        # Phase 2 admission: Check tenant connection quota (only on first auth for this connection)
        case maybe_claim_tenant_slot(tenant_id) do
          :ok ->
            # Add user_id and auth_info to request_data for downstream processing
            request_data_with_user =
              request_data
              |> Map.put(:user_id, user_id)
              |> Map.put(:auth_info, auth_info)

            dispatch_authenticated_request(
              socket,
              request_data,
              request_data_with_user,
              user_id,
              auth_info,
              tenant_id,
              connection_id
            )

          {:error, :tenant_quota_exceeded} ->
            Logger.warning(
              "Tenant quota exceeded for #{tenant_id}, rejecting connection from #{request_data.client_ip}"
            )

            send_error_response(socket, 503, "Service Unavailable - Connection quota exceeded")
            close_socket(socket)
        end

      {:error, reason} ->
        Logger.warning(
          "Authentication failed for IP #{request_data.client_ip}: #{inspect(reason)}"
        )

        # Record failed auth attempt for rate limiting
        AuthRateLimiter.record_failure(request_data.client_ip)

        # Send 407 Proxy Authentication Required and close
        response = Authenticator.build_auth_required_response()
        send_to_socket(socket, response)
        close_socket(socket)
    end
  end

  defp dispatch_authenticated_request(
         socket,
         %{method: "CONNECT"} = request_data,
         request_data_with_user,
         _user_id,
         _auth_info,
         tenant_id,
         connection_id
       ) do
    # Emit connect_setup telemetry (auth + pre-processing time)
    process_start_time =
      Map.get(request_data, :process_start_time, System.monotonic_time(:microsecond))

    setup_duration = System.monotonic_time(:microsecond) - process_start_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :connect_setup],
      %{duration: setup_duration},
      %{method: "CONNECT", client_ip: request_data.client_ip, tenant_id: tenant_id}
    )

    handle_connect_request(socket, request_data_with_user, connection_id)
  end

  defp dispatch_authenticated_request(
         socket,
         request_data,
         _request_data_with_user,
         user_id,
         auth_info,
         tenant_id,
         _connection_id
       ) do
    auth_method = Map.get(auth_info, :method, "unknown")
    auth_ip = Map.get(auth_info, :ip) || request_data.client_ip

    Logger.debug("✓ Authenticated - Method: #{auth_method}, IP: #{auth_ip}")

    # Check if HTTP/1.1 cleartext is allowed for this tenant
    allowed_inbound = Settings.get_allowed_inbound_protocols_set(tenant_id)

    if MapSet.member?(allowed_inbound, :http1) do
      # Record plain HTTP inbound connection (once per connection)
      inbound_id = maybe_record_plain_http_connection(socket, request_data, tenant_id)

      # Legacy parse-reserialize forwarding was removed (feature 024). The
      # streaming path serves all plain HTTP/1.1 traffic; this clause is only
      # reachable when the request head was fragmented across TCP segments so
      # streaming auth dispatch returned `:continue` (CONNECT is handled by the
      # clause above). With no legacy forwarder to fall back to, refuse. This
      # measured zero under the legacy-removal soak.
      _ = user_id

      Logger.warning(
        "[legacy-removed] plain HTTP/1.1 reached the retired parse-reserialize tail " <>
          "(tenant=#{tenant_id} ip=#{request_data.client_ip}) — refusing 502"
      )

      send_error_response(socket, 502, "Bad Gateway")
      close_connection(socket, inbound_id, :normal)
    else
      Logger.warning(
        "Protocol not allowed: tenant=#{tenant_id} protocol=http1 client_ip=#{request_data.client_ip}"
      )

      send_error_response(socket, 403, "Protocol not allowed for this tenant")
      close_connection(socket, nil, :normal)
    end
  end

  defp handle_connect_request(socket, request_data, _connection_id) do
    request_start_time = System.monotonic_time(:microsecond)

    user_id = Map.get(request_data, :user_id)
    auth_info = Map.get(request_data, :auth_info, %{})
    {host, port} = parse_connect_target(request_data.uri)

    # Combined log line with all relevant info (connection_id comes from Logger metadata)
    auth_method = Map.get(auth_info, :method, "unknown")
    display_name = Map.get(auth_info, :display_name, "-")
    tenant_id = Map.get(auth_info, :tenant_id) || "-"
    user_display = user_id || "-"
    client_ip = request_data.client_ip

    # auth_method flows via auth_info to record_inbound_connection_open

    Logger.debug(
      "[CONNECT] #{host}:#{port} ✓ #{auth_method}/#{display_name} (ip: #{client_ip}, user: #{user_display}, tenant: #{tenant_id})"
    )

    route_connect_request(
      socket,
      request_data,
      host,
      port,
      request_start_time,
      user_id,
      auth_info
    )
  end

  defp parse_connect_target({_scheme, host, port}) when is_integer(port), do: {host, port}

  defp parse_connect_target({_scheme, host, port}) when is_binary(port),
    do: {host, safe_parse_port(port)}

  defp parse_connect_target(host_port) when is_binary(host_port),
    do: parse_host_port_string(host_port)

  defp parse_connect_target(other), do: parse_host_port_string(to_string(other))

  defp parse_host_port_string(host_port) do
    case String.split(host_port, ":") do
      [host, port_str] ->
        {host, safe_parse_port(port_str)}

      [host] ->
        {host, 443}

      _ ->
        Logger.error("Invalid host:port format: #{host_port}")
        {host_port, 443}
    end
  end

  defp safe_parse_port(port_str) do
    case Integer.parse(port_str) do
      {port, _} when port > 0 and port <= 65_535 -> port
      _ -> 443
    end
  end

  defp route_connect_request(
         socket,
         request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    case TestMatcher.check_test_header(request_data.headers) do
      {:test_id, test_id} ->
        Logger.debug("[CONNECT] 🎭 TEST CONNECT detected for test ID: #{test_id}")

        handle_mocked_connect(
          socket,
          request_data,
          host,
          port,
          test_id,
          request_start_time,
          user_id,
          auth_info
        )

      action
      when action == :no_header or
             (is_tuple(action) and elem(action, 0) in [:auto_create, :auto_update, :auto_delete]) ->
        # Auto-mock headers on CONNECT are ignored — they're checked per-request
        # inside the SSL tunnel to avoid persisting for the entire tunnel lifetime
        handle_non_test_connect(
          socket,
          request_data,
          host,
          port,
          request_start_time,
          user_id,
          auth_info
        )
    end
  end

  defp handle_non_test_connect(
         socket,
         request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)

    if should_intercept_connect?(tenant_id, host) do
      Logger.debug("[CONNECT] Intercepting traffic for #{host}:#{port} (host not ignored)")

      handle_connect_with_protocol_detection(
        socket,
        request_data,
        host,
        port,
        request_start_time,
        user_id,
        auth_info
      )
    else
      handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data)
    end
  end

  defp should_intercept_connect?(nil, _host), do: false

  defp should_intercept_connect?(tenant_id, host) do
    # BREAKING CHANGE (vs previous behavior): Previously, CONNECT tunnels were only
    # intercepted when routing rules existed for the host. Now all non-ignored hosts
    # are intercepted so HTTPS exchanges are recorded for record_all tenants.
    # Tenants wanting transparent passthrough should add hosts to ignored_hosts.
    #
    # Routing rules can still selectively skip recording for specific hosts,
    # but that happens after interception (requires decrypted traffic to evaluate rules).
    not should_ignore_host?(host, tenant_id)
  end

  defp handle_connect_with_protocol_detection(
         socket,
         request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    # Intercept traffic to detect protocol (TLS, HTTP, etc.)
    # This allows us to inspect and record both HTTP and HTTPS requests
    Logger.debug("[CONNECT] Intercepting traffic for #{host}:#{port} to detect protocol")

    # Use intercepted mode for protocol detection
    handle_intercepted_connect(
      socket,
      request_data,
      host,
      port,
      request_start_time,
      user_id,
      auth_info
    )
  end

  defp handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data) do
    # Track intentional passthrough (ignored hosts)
    tenant_id = Map.get(auth_info, :tenant_id)
    client_ip = get_client_ip(socket)

    if tenant_id do
      # Emit telemetry event for intentional passthrough connection
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          client_ip: client_ip,
          timestamp: System.system_time(:millisecond)
        }
      )
    end

    # SECURITY: Validate host to prevent SSRF attacks
    ssrf_allowlist = Application.get_env(:reactive_proxy, :ssrf_connect_allowlist, [])

    case SsrfProtection.validate_connection(host, port, allowlist: ssrf_allowlist) do
      :ok ->
        # Host validation passed, proceed with connection
        connect_to_upstream(
          socket,
          host,
          port,
          request_data,
          client_ip,
          tenant_id,
          user_id,
          auth_info
        )

      {:error, reason} ->
        Logger.error(
          "[CONNECT] ⛔ SSRF protection blocked connection to #{host}:#{port} - reason: #{inspect(reason)}"
        )

        error_response = """
        HTTP/1.1 403 Forbidden\r
        Content-Type: text/plain\r
        Connection: close\r
        \r
        Access denied
        """

        send_to_socket(socket, error_response)
        :gen_tcp.close(socket)
        :error
    end
  end

  # Connect to upstream server (extracted for clarity after SSRF check)
  # Note: Initially passive for TLS handshake capture, then switched to active mode for tunnel
  defp connect_to_upstream(
         socket,
         host,
         port,
         request_data,
         client_ip,
         tenant_id,
         user_id,
         auth_info
       ) do
    connect_start = System.monotonic_time(:microsecond)

    case :gen_tcp.connect(
           String.to_charlist(host),
           port,
           [:binary, active: false, packet: :raw],
           30_000
         ) do
      {:ok, upstream_socket} ->
        # Send 200 Connection established to client
        response = "HTTP/1.1 200 Connection established\r\n\r\n"

        case send_to_socket(socket, response) do
          :ok ->
            Logger.debug("[CONNECT] 🔓 Passthrough tunnel established: #{host}:#{port}")
            # Set client socket to raw mode for tunneling
            :inet.setopts(socket, [{:packet, :raw}, {:active, false}])

            # Capture TLS handshake metadata before starting blind tunnel
            case capture_passthrough_tls_handshake(socket, upstream_socket) do
              {:ok, tls_info} ->
                # Record passthrough connection
                inbound_id =
                  record_passthrough_connection(
                    socket,
                    host,
                    port,
                    client_ip,
                    tenant_id,
                    tls_info
                  )

                # Start tunnel for remaining traffic
                # tunnel_data handles active mode setup and socket control transfer
                tunnel_data(socket, upstream_socket, tenant_id, host, inbound_id)

              {:error, :fatal} ->
                # Handshake forwarding failed — connection is broken, close both sides
                Logger.error(
                  "[CONNECT] Passthrough tunnel aborted due to handshake forwarding failure: #{host}:#{port}"
                )

                :gen_tcp.close(upstream_socket)
                :gen_tcp.close(socket)
            end

          {:error, reason} ->
            Logger.error("[CONNECT] Failed to send response: #{inspect(reason)}")
            :gen_tcp.close(upstream_socket)
            :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.error(
          "[CONNECT] Failed to connect to upstream #{host}:#{port}: #{inspect(reason)}"
        )

        # Send error response to client with details
        headers = Map.get(request_data, :headers, [])
        send_error_response(socket, 502, "Bad Gateway", headers, reason)

        # Record the failed CONNECT exchange (after sending response to minimize client latency)
        if tenant_id && should_record_exchange(request_data, tenant_id) &&
             should_record_based_on_rate_limit(tenant_id) do
          url = "https://#{host}:#{port}"
          connect_duration = System.monotonic_time(:microsecond) - connect_start
          # Normalize headers to lowercase for consistency with other exchange recordings
          normalized_request_data = downcase_request_headers(request_data)

          prepared_request =
            HttpExchangeRecorder.broadcast_request(
              normalized_request_data,
              url,
              user_id,
              auth_info,
              nil
            )

          error_message = "Failed to connect to upstream #{host}:#{port}: #{inspect(reason)}"

          HttpExchangeRecorder.record_failed_exchange_async(
            prepared_request,
            error_message,
            connect_duration,
            502,
            "Connection failed",
            "text/plain"
          )
        end

        :gen_tcp.close(socket)
    end
  end

  # Capture TLS handshake from passthrough tunnel.
  # Reads ClientHello from client → forwards to upstream → reads ServerHello from upstream → forwards to client.
  # Returns {:ok, tls_info_map} or {:error, :fatal} if the connection is broken.
  #
  # IMPORTANT: Each recv'd packet MUST be forwarded before we do anything else.
  # If forwarding fails after recv, the connection is broken and we must signal the caller
  # to close both sockets (not start the tunnel).
  defp capture_passthrough_tls_handshake(client_socket, upstream_socket) do
    # Step 1: Read ClientHello from client
    case :gen_tcp.recv(client_socket, 0, 5000) do
      {:ok, client_hello_bytes} ->
        # Step 2: Forward ClientHello to upstream — MUST succeed or connection is broken
        case :gen_tcp.send(upstream_socket, client_hello_bytes) do
          :ok ->
            client_info = parse_client_hello_safe(client_hello_bytes)

            # Step 3: Read ServerHello from upstream
            case :gen_tcp.recv(upstream_socket, 0, 5000) do
              {:ok, server_hello_bytes} ->
                # Step 4: Forward ServerHello to client — MUST succeed or connection is broken
                case :gen_tcp.send(client_socket, server_hello_bytes) do
                  :ok ->
                    server_info = parse_server_hello_safe(server_hello_bytes)
                    server_cert_info = extract_passthrough_server_cert(server_hello_bytes)

                    tls_info =
                      %{}
                      |> maybe_put(:sni_hostname, client_info[:sni_hostname])
                      |> maybe_put(:tls_version, server_info[:tls_version])
                      |> maybe_put(:cipher_suite, server_info[:cipher_suite])
                      |> maybe_put(:alpn_protocol, server_info[:alpn_protocol])
                      |> Map.merge(server_cert_info)

                    {:ok, tls_info}

                  {:error, reason} ->
                    Logger.error(
                      "[CONNECT] Failed to forward ServerHello to client: #{inspect(reason)}"
                    )

                    {:error, :fatal}
                end

              {:error, reason} ->
                Logger.error(
                  "[CONNECT] Failed to recv ServerHello from upstream: #{inspect(reason)}"
                )

                {:error, :fatal}
            end

          {:error, reason} ->
            Logger.error(
              "[CONNECT] Failed to forward ClientHello to upstream: #{inspect(reason)}"
            )

            {:error, :fatal}
        end

      {:error, reason} ->
        # Client didn't send anything yet — no bytes consumed, safe to skip
        Logger.warning(
          "[CONNECT] TLS handshake capture: no ClientHello received: #{inspect(reason)} — skipping metadata"
        )

        {:ok, %{}}
    end
  rescue
    error ->
      Logger.error("[CONNECT] TLS handshake capture crashed: #{inspect(error)}")
      {:error, :fatal}
  end

  defp parse_client_hello_safe(data) do
    case TlsHandshakeParser.parse_client_hello(data) do
      {:ok, info} -> info
      :error -> %{}
    end
  end

  defp parse_server_hello_safe(data) do
    case TlsHandshakeParser.parse_server_hello(data) do
      {:ok, info} -> info
      :error -> %{}
    end
  end

  defp extract_passthrough_server_cert(server_bytes) do
    case TlsHandshakeParser.parse_server_certificates(server_bytes) do
      {:ok, [first_cert | _]} ->
        %{
          server_cert_fingerprint: first_cert[:fingerprint_sha256],
          server_cert_subject: first_cert[:subject],
          server_cert_issuer: first_cert[:issuer]
        }

      _ ->
        %{}
    end
  end

  defp record_passthrough_connection(socket, host, port, client_ip, tenant_id, tls_info) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = get_socket_peername_port(socket)

    inbound_id =
      ConnectionRecorder.record_inbound_open(
        %{
          connection_id: connection_id,
          connection_type: :passthrough,
          client_ip: client_ip,
          client_port: client_port,
          target_host: host,
          target_port: port,
          tenant_id: tenant_id
        }
        |> Map.merge(tls_info)
      )

    inbound_id
  end

  # Removed duplicate handle_http_intercepted_connect - now using protocol detection instead

  defp handle_intercepted_connect(
         socket,
         request_data,
         host,
         port,
         _request_start_time,
         user_id,
         auth_info
       ) do
    Logger.debug("[CONNECT] 🔍 Preparing interception for #{host}:#{port} - will detect protocol")
    Logger.debug("[CONNECT] Getting certificate for #{host}...")
    tenant_id = Map.get(auth_info, :tenant_id)

    cert_result =
      host
      |> CertificateManager.get_certificate_for_domain(tenant_id)
      |> normalize_certificate_result()

    case cert_result do
      {:ok, cert_file, key_file} ->
        Logger.debug("[CONNECT] Got certificate for #{host}, setting up SSL termination")
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.debug("[CONNECT] Sending response: 200 Connection established")

        case send_to_socket(socket, response) do
          :ok ->
            Logger.debug("[CONNECT] Response sent successfully, detecting tunnel protocol")

            setup_protocol_detection(
              socket,
              cert_file,
              key_file,
              host,
              port,
              request_data,
              user_id,
              auth_info
            )

          {:error, reason} ->
            Logger.error("[CONNECT] Failed to send response: #{inspect(reason)}")
        end

      {:error, reason} ->
        Logger.error("[CONNECT] Failed to get certificate for #{host}: #{reason}")
        Logger.debug("[CONNECT] Falling back to passthrough mode")

        if tenant_id do
          PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
            type: :https_fallback,
            host: host,
            reason: :certificate_generation_failed
          })
        end

        handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data)
    end
  end

  # Helper functions for handle_intercepted_connect complexity reduction

  # Normalize certificate format to always return {cert_file, key_file}
  defp normalize_certificate_result({:ok, cert_file, key_file}), do: {:ok, cert_file, key_file}

  defp normalize_certificate_result({:ok, {_private_key, _certificate, cert_file, key_file}}),
    do: {:ok, cert_file, key_file}

  defp normalize_certificate_result({:error, reason}), do: {:error, reason}

  # Detect protocol from first byte and handle accordingly
  defp detect_and_handle_protocol(
         socket,
         first_byte,
         cert_file,
         key_file,
         host,
         port,
         request_data,
         user_id,
         auth_info,
         alpn_protocols
       ) do
    _tenant_id = Map.get(auth_info, :tenant_id)

    cond do
      # TLS handshake detected (0x16)
      first_byte == 0x16 ->
        Logger.debug("[CONNECT] TLS detected (byte 0x16), starting SSL MITM")

        perform_ssl_handshake(
          socket,
          cert_file,
          key_file,
          host,
          port,
          request_data,
          user_id,
          auth_info,
          alpn_protocols
        )

      # HTTP method detected
      first_byte in [?G, ?P, ?D, ?H, ?O, ?C, ?T] ->
        Logger.debug(
          "[CONNECT] Plain HTTP detected (byte #{<<first_byte>>}), processing HTTP requests"
        )

        :inet.setopts(socket, packet: :http_bin, packet_size: 65_536, active: false)
        handle_http1_connection(socket, <<>>, user_id, request_data.client_ip)

      # Unknown protocol - default to SSL attempt
      true ->
        Logger.warning(
          "[CONNECT] Unknown protocol (0x#{Integer.to_string(first_byte, 16)}), trying SSL"
        )

        perform_ssl_handshake(
          socket,
          cert_file,
          key_file,
          host,
          port,
          request_data,
          user_id,
          auth_info,
          nil
        )
    end
  end

  # Perform SSL handshake and continue with SSL request handling
  defp perform_ssl_handshake(
         socket,
         cert_file,
         key_file,
         host,
         port,
         request_data,
         user_id,
         auth_info,
         alpn_protocols
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)

    # NOTE: TLS 1.3 session tickets are NOT supported for TCP->SSL upgrades in Erlang OTP.
    # The ssl:handshake/3 function only creates session_id_tracker, not session_tickets_tracker.
    # Session ticket workers require a listen socket (created via ssl:listen/2) for lifecycle management.
    # See: https://github.com/erlang/otp/blob/master/lib/ssl/src/tls_socket.erl (upgrade/4 function)
    #
    # Performance optimizations that DO work for TCP->SSL upgrades:
    # - TLS 1.3 preference: 1-RTT handshake vs 2-RTT for TLS 1.2 (~40% faster)
    # - reuse_sessions: TLS 1.2 session resumption (session IDs)
    # - Socket buffer tuning: Reduces syscall overhead
    # - TCP_NODELAY: Eliminates Nagle algorithm delay

    ssl_opts = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      # TLS 1.3 preferred for faster 1-RTT handshakes (vs 2-RTT for TLS 1.2)
      versions: [:"tlsv1.3", :"tlsv1.2"],
      # TLS 1.2 session resumption via session IDs (works for upgrades)
      reuse_sessions: true,
      # TLS 1.3 session tickets disabled - not supported for TCP->SSL upgrades
      session_tickets: :disabled,
      # Secure renegotiation for TLS 1.2
      secure_renegotiate: true,
      # Socket buffer tuning for faster handshakes
      sndbuf: 256 * 1024,
      recbuf: 256 * 1024,
      nodelay: true
    ]

    ssl_opts =
      if alpn_protocols,
        do: [{:alpn_preferred_protocols, alpn_protocols} | ssl_opts],
        else: ssl_opts

    handshake_start = System.monotonic_time(:microsecond)

    # Reduced timeout from 5000ms - 2000ms covers even high-latency clients (TLS 1.2 ~500ms worst case)
    result = :ssl.handshake(socket, ssl_opts, 2000)
    handshake_duration = System.monotonic_time(:microsecond) - handshake_start

    :telemetry.execute(
      [:reactive_proxy, :ssl, :client_handshake],
      %{duration: handshake_duration},
      %{host: host, port: port, tenant_id: tenant_id, success: match?({:ok, _}, result)}
    )

    case result do
      {:ok, ssl_socket} ->
        Logger.debug(
          "[CONNECT] SSL handshake succeeded for #{host} in #{div(handshake_duration, 1000)}ms"
        )

        # Update connection type to HTTPS after successful SSL handshake
        update_connection_type(:https)
        set_connection_shutdown_target({:sync_socket, ssl_socket, :ssl})

        # Record inbound connection with TLS info
        inbound_id =
          record_inbound_connection_open(
            ssl_socket,
            cert_file,
            host,
            port,
            request_data.client_ip,
            tenant_id,
            handshake_duration,
            Map.get(auth_info, :method)
          )

        # Enrich auth_info so inbound_connection_id flows explicitly to exchange recording
        auth_info = Map.put(auth_info, :inbound_connection_id, inbound_id)

        :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])
        conn_stats = %{request_count: 0, bytes_sent: 0, bytes_received: 0}

        handle_ssl_requests(
          ssl_socket,
          host,
          port,
          request_data.client_ip,
          user_id,
          auth_info,
          conn_stats
        )

      {:error, reason} ->
        Logger.error("[CONNECT] SSL handshake failed: #{inspect(reason)}")
        Logger.debug("[CONNECT] Falling back to tunnel for #{host}")

        inbound_id =
          record_client_handshake_error(
            tenant_id,
            host,
            port,
            reason,
            cert_file,
            socket,
            request_data.client_ip
          )

        fallback_to_tunnel(socket, host, port, tenant_id, request_data.client_ip, inbound_id)
    end
  end

  # Setup connection for protocol detection after sending 200 response
  defp setup_protocol_detection(
         socket,
         cert_file,
         key_file,
         host,
         port,
         request_data,
         user_id,
         auth_info
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)
    alpn_protocols = get_alpn_protocols(tenant_id)

    :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
    :gen_tcp.controlling_process(socket, self())

    # Wait for first byte of TLS handshake or HTTP/2 preface
    # Note: 1 second timeout. Longer timeouts (5s) allow more connections under
    # high load but cause resource exhaustion and worse overall performance.
    # Under extreme concurrency (1000+), some connections will timeout here.
    case :gen_tcp.recv(socket, 1, 1000) do
      {:ok, <<first_byte>>} ->
        case :gen_tcp.unrecv(socket, <<first_byte>>) do
          :ok ->
            detect_and_handle_protocol(
              socket,
              first_byte,
              cert_file,
              key_file,
              host,
              port,
              request_data,
              user_id,
              auth_info,
              alpn_protocols
            )

          {:error, unrecv_error} ->
            Logger.error("[CONNECT] unrecv failed: #{inspect(unrecv_error)}")
            :gen_tcp.close(socket)
        end

      {:error, :timeout} ->
        Logger.warning("[CONNECT] Timeout waiting for tunnel data")
        :gen_tcp.close(socket)

      {:error, reason} ->
        Logger.error("[CONNECT] Failed to read from tunnel: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp handle_mocked_connect(
         socket,
         request_data,
         host,
         port,
         mock_id,
         request_start_time,
         user_id,
         auth_info
       ) do
    # Don't record CONNECT requests - they're just tunnel setup
    Logger.info(
      "[CONNECT] 🎭 MOCK mode for #{host}:#{port} (mock_id: #{mock_id}) - will terminate SSL without upstream"
    )

    # Generate certificate for this domain
    Logger.debug("[CONNECT] Getting certificate for mocked #{host}...")
    tenant_id = Map.get(auth_info, :tenant_id)

    case CertificateManager.get_certificate_for_domain(host, tenant_id) do
      {:ok, {_private_key, _certificate}} ->
        Logger.debug(
          "[CONNECT] Got certificate for #{host}, setting up SSL termination for mocked requests"
        )

        # Send 200 Connection established
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.debug("[CONNECT] Sending response: 200 Connection established (mock)")

        case send_to_socket(socket, response) do
          :ok ->
            Logger.debug("[CONNECT] Response sent successfully for mocked connection")

            # Set socket to raw mode for SSL
            :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
            :gen_tcp.controlling_process(socket, self())

            # Get certificate files
            cert_name = CertificateManager.get_cert_name_for_host(host)

            certs_dir =
              Application.get_env(:reactive_proxy, :storage_paths, [])[:ssl_certs_dir] ||
                "priv/ssl/certs"

            cert_file = Path.join(certs_dir, "#{cert_name}.pem")
            key_file = Path.join(certs_dir, "#{cert_name}-key.pem")

            # Handle SSL termination with mock-only mode
            handle_mocked_ssl_termination(
              socket,
              host,
              port,
              key_file,
              cert_file,
              mock_id,
              user_id,
              auth_info,
              request_data.client_ip
            )

          {:error, reason} ->
            Logger.error("Failed to send CONNECT response for mock: #{inspect(reason)}")
            :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.error("Failed to get certificate for mocked #{host}: #{reason}")

        # Send error to client with details
        headers = Map.get(request_data, :headers, [])
        send_error_response(socket, 502, "Bad Gateway", headers, reason)

        # Record the failed mocked CONNECT exchange (after sending response)
        if tenant_id && should_record_exchange(request_data, tenant_id) &&
             should_record_based_on_rate_limit(tenant_id) do
          url = "https://#{host}:#{port}"
          response_time = System.monotonic_time(:microsecond) - request_start_time
          # Normalize headers to lowercase for consistency with other exchange recordings
          normalized_request_data = downcase_request_headers(request_data)

          prepared_request =
            HttpExchangeRecorder.broadcast_request(
              normalized_request_data,
              url,
              user_id,
              auth_info,
              nil
            )

          error_reason = "Certificate generation failed for mocked host: #{inspect(reason)}"

          HttpExchangeRecorder.record_failed_exchange_async(
            prepared_request,
            error_reason,
            response_time,
            502,
            "Certificate generation failed",
            "text/plain"
          )
        end

        :gen_tcp.close(socket)
    end
  end

  defp handle_mocked_ssl_termination(
         client_socket,
         host,
         port,
         key_file,
         cert_file,
         mock_mock_id,
         _user_id,
         auth_info,
         real_client_ip
       ) do
    Logger.info(
      "🎭 Starting SSL termination for MOCKED connection to #{host} - NO upstream connection"
    )

    # Use the real client IP from PROXY protocol if available, otherwise get from socket
    client_ip = real_client_ip || get_client_ip(client_socket)
    Logger.info("Using client IP for mocked SSL requests: #{client_ip}")

    # Get tenant_id for error recording
    tenant_id = Map.get(auth_info, :tenant_id)

    # SSL options with certificate files and ALPN support
    ssl_opts = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.2", :"tlsv1.3"],
      alpn_preferred_protocols: ["h2", "http/1.1"]
    ]

    Logger.debug("SSL options configured for mocked #{host}, attempting SSL handshake with ALPN")

    try do
      # Ensure socket is in the right state for SSL
      :inet.setopts(client_socket, [{:active, false}, {:mode, :binary}, {:packet, :raw}])

      # Try SSL handshake with client
      case :ssl.handshake(client_socket, ssl_opts, 10_000) do
        {:ok, ssl_socket} ->
          Logger.info("🔓 SSL handshake SUCCESS for MOCKED #{host}")

          # Check which protocol was negotiated via ALPN
          negotiated_protocol = :ssl.negotiated_protocol(ssl_socket)

          Logger.info(
            "[SSL MOCK] ALPN negotiated protocol for #{host}: #{inspect(negotiated_protocol)}"
          )

          case negotiated_protocol do
            {:ok, "h2"} ->
              # HTTP/2 was negotiated - mocked responses don't support HTTP/2 yet
              # Fall back to HTTP/1.1 for mock responses
              Logger.warning(
                "[SSL MOCK] HTTP/2 requested but not supported for mocked responses, using HTTP/1.1"
              )

              # Set up for HTTP packet parsing
              :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

              # Handle all SSL requests as mocked - never connect to upstream
              handle_fully_mocked_ssl_requests(
                ssl_socket,
                host,
                port,
                client_ip,
                mock_mock_id,
                auth_info
              )

            _ ->
              # HTTP/1.1 or no ALPN - use HTTP/1.1 handler
              Logger.info("[SSL MOCK] Using HTTP/1.1 handler for mocked #{host}")

              # Set up for HTTP packet parsing
              :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

              # Handle all SSL requests as mocked - never connect to upstream
              handle_fully_mocked_ssl_requests(
                ssl_socket,
                host,
                port,
                client_ip,
                mock_mock_id,
                auth_info
              )
          end

        {:error, reason} ->
          Logger.error("SSL handshake failed for mocked #{host}: #{inspect(reason)}")

          # Record client handshake error (also records inbound connection)
          inbound_id =
            record_client_handshake_error(
              tenant_id,
              host,
              port,
              reason,
              cert_file,
              client_socket,
              client_ip
            )

          close_connection(client_socket, inbound_id, :handshake_error)
      end
    rescue
      error ->
        Logger.error("Exception in mocked SSL termination for #{host}: #{inspect(error)}")
        :gen_tcp.close(client_socket)
    catch
      :exit, reason ->
        Logger.error("Process exit during mocked SSL termination for #{host}: #{inspect(reason)}")
        :gen_tcp.close(client_socket)
        :error
    end
  end

  # Get ALPN protocols for the MITM TLS leaf cert.
  #
  # Inbound ALPN is gated on what the proxy can plausibly serve end-to-end.
  # Since the streaming substrate now includes the H2 holder's H2→H1 bridge
  # (auto-engaged when `allowed_outbound_protocols` lacks h2/h2c), inbound
  # `h2` is serviceable so long as the tenant has ANY HTTP outbound
  # (h2/h2c via holder, or h1/https1 via bridge). The previous
  # `min(allowed_inbound, allowed_outbound)` rule predated the bridge and
  # stripped `h2` for h1-only-outbound tenants — that broke the
  # `https2_https1` shape (T099).
  defp get_alpn_protocols(tenant_id) do
    inbound_set = ReactiveProxy.Settings.get_allowed_inbound_protocols_set(tenant_id)
    outbound_set = ReactiveProxy.Settings.get_allowed_outbound_protocols_set(tenant_id)

    alpn_protocols = compute_alpn_protocols(inbound_set, outbound_set)

    Logger.debug(
      "[ALPN] Tenant #{tenant_id} MITM ALPN (inbound ∩ outbound-serviceable, holder bridge included): #{inspect(alpn_protocols)}"
    )

    alpn_protocols
  end

  @doc """
  Compute the MITM ALPN advertise list from a tenant's allowed inbound and
  outbound protocol sets. Pure (no settings lookup) so it is unit-testable
  across the full inbound × outbound matrix.

  Both gates account for the streaming holder bridges: an inbound protocol is
  advertised whenever the tenant has ANY HTTP outbound, because the holder
  transparently bridges across protocols in either direction
  (H2-in→H1-out and H1-in→H2-out).

  Returns `nil` when nothing can be served (so the listener falls back to its
  default ALPN handling).

  ## Bridge regression pins

  - **`h2` gate** (T099): advertise `h2` when inbound allows `:h2` and the
    tenant has any HTTP outbound, even if outbound is h1-only — the H2→H1
    bridge serves it. Stripping `h2` here broke `https2_https1`.
  - **`http/1.1` gate**: advertise `http/1.1` when inbound allows `:https1`
    and the tenant has any HTTP outbound, even if outbound is h2-only — the
    H1→H2 bridge serves it. This gate previously required an h1-capable
    outbound, which broke WebSocket (an h1-inbound TLS upgrade) for
    h2-only-outbound tenants: the handshake failed with `no_application_protocol`
    before any HTTP. Symmetric to the T099 `h2` bug.
  """
  @spec compute_alpn_protocols(MapSet.t(), MapSet.t()) :: [String.t()] | nil
  def compute_alpn_protocols(inbound_set, outbound_set) do
    h2_capable_outbound? =
      MapSet.member?(outbound_set, :h2) or MapSet.member?(outbound_set, :h2c)

    h1_capable_outbound? =
      MapSet.member?(outbound_set, :https1) or MapSet.member?(outbound_set, :http1)

    any_http_outbound? = h2_capable_outbound? or h1_capable_outbound?

    []
    |> then(fn acc ->
      if MapSet.member?(inbound_set, :https1) and any_http_outbound?,
        do: ["http/1.1" | acc],
        else: acc
    end)
    |> then(fn acc ->
      if MapSet.member?(inbound_set, :h2) and any_http_outbound?,
        do: ["h2" | acc],
        else: acc
    end)
    |> case do
      [] -> nil
      list -> list
    end
  end

  # Perform the actual SSL server handshake with multiple approaches

  defp handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info, conn_stats) do
    # Update last activity timestamp for this connection
    touch_connection_activity()

    tenant_id = if auth_info, do: Map.get(auth_info, :tenant_id), else: nil
    inbound_id = if auth_info, do: Map.get(auth_info, :inbound_connection_id)

    if shutting_down?() do
      Logger.info(
        "[proxy-shutdown] HTTPS keep-alive loop bailing after completed request (host=#{host} client=#{inspect(client_ip)})"
      )

      close_connection(ssl_socket, inbound_id, :normal, conn_stats)
    else
      do_handle_ssl_requests(
        ssl_socket,
        host,
        port,
        client_ip,
        user_id,
        auth_info,
        conn_stats,
        tenant_id,
        inbound_id
      )
    end
  end

  defp do_handle_ssl_requests(
         ssl_socket,
         host,
         port,
         client_ip,
         user_id,
         auth_info,
         conn_stats,
         tenant_id,
         inbound_id
       ) do
    negotiated_protocol = :ssl.negotiated_protocol(ssl_socket)
    Logger.debug("[SSL] ALPN negotiated: #{inspect(negotiated_protocol)} for #{host}")

    inbound_set =
      if tenant_id,
        do: ReactiveProxy.Settings.get_allowed_inbound_protocols_set(tenant_id),
        else: MapSet.new([:http1, :https1, :h2c, :h2, :ws, :wss])

    case negotiated_protocol do
      {:ok, "h2"} ->
        if MapSet.member?(inbound_set, :h2) do
          handle_http2_negotiated(ssl_socket, host, client_ip, user_id, auth_info)
        else
          Logger.warning(
            "Protocol not allowed: tenant=#{tenant_id} protocol=h2 client_ip=#{client_ip}"
          )

          send_ssl_error_response(ssl_socket, 403, "Protocol not allowed for this tenant")
          close_connection(ssl_socket, inbound_id, :normal, conn_stats)
        end

      _ ->
        if MapSet.member?(inbound_set, :https1) do
          handle_http1_ssl_request(
            ssl_socket,
            host,
            port,
            client_ip,
            user_id,
            auth_info,
            conn_stats
          )
        else
          Logger.warning(
            "Protocol not allowed: tenant=#{tenant_id} protocol=https1 client_ip=#{client_ip}"
          )

          send_ssl_error_response(ssl_socket, 403, "Protocol not allowed for this tenant")
          close_connection(ssl_socket, inbound_id, :normal, conn_stats)
        end
    end
  end

  defp handle_http2_negotiated(ssl_socket, host, client_ip, user_id, auth_info) do
    Logger.debug("[SSL] HTTP/2 negotiated via ALPN for #{host}, validating connection preface")
    :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])

    inbound_id = if auth_info, do: Map.get(auth_info, :inbound_connection_id)
    tenant_id = if auth_info, do: Map.get(auth_info, :tenant_id)
    expected_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

    case :ssl.recv(ssl_socket, 24, 5000) do
      {:ok, ^expected_preface} ->
        Logger.debug("[SSL] HTTP/2 preface validated for #{host}, starting handler")
        connection_id = :erlang.unique_integer([:positive])

        # T044/T046: route through the byte-faithful dispatcher. PathSelector
        # consults the tenant's H2 outbound allowance; if granted, the H2
        # connection is forwarded byte-faithful (entry point :h2_alpn).
        # Otherwise dispatch falls back to the existing GenServer handler.
        h2_stats =
          Http2Handler.dispatch_streaming_or_handle(
            ssl_socket,
            tenant_id,
            protocol: :tls_alpn_h2,
            remaining_data: <<>>,
            connection_id: connection_id,
            client_ip: client_ip,
            user_id: user_id,
            auth_info: auth_info,
            socket_type: :ssl,
            settings_sent: false
          )

        stats = normalize_h2_stats(h2_stats)
        close_connection(ssl_socket, inbound_id, :normal, stats)

      {:ok, invalid_preface} ->
        Logger.error("[SSL] Invalid HTTP/2 preface for #{host}: #{inspect(invalid_preface)}")
        close_connection(ssl_socket, inbound_id, :normal)

      {:error, reason} ->
        Logger.error("[SSL] Failed to read HTTP/2 preface for #{host}: #{inspect(reason)}")
        close_connection(ssl_socket, inbound_id, :normal)
    end
  end

  defp normalize_h2_stats(nil), do: %{request_count: 0, bytes_sent: 0, bytes_received: 0}
  defp normalize_h2_stats(:ok), do: %{request_count: 0, bytes_sent: 0, bytes_received: 0}

  defp normalize_h2_stats(h2_stats) when is_map(h2_stats) do
    %{
      request_count: h2_stats[:request_count] || h2_stats[:streams_total] || 0,
      bytes_sent: h2_stats[:bytes_sent] || h2_stats[:bytes_out] || 0,
      bytes_received: h2_stats[:bytes_received] || h2_stats[:bytes_in] || 0
    }
  end

  defp normalize_h2_stats(_other),
    do: %{request_count: 0, bytes_sent: 0, bytes_received: 0}

  defp handle_http1_ssl_request(ssl_socket, host, port, client_ip, user_id, auth_info, conn_stats) do
    Logger.debug("[SSL] No HTTP/2 ALPN negotiated for #{host}, parsing as HTTP/1.1")

    tenant_id = if auth_info, do: Map.get(auth_info, :tenant_id), else: nil
    inbound_id = if auth_info, do: Map.get(auth_info, :inbound_connection_id)

    # Legacy parse-reserialize SSL forwarding was removed (feature 024), so
    # `maybe_dispatch_streaming_ssl` always takes ownership and returns
    # `:handled` (the streaming forwarder, or a 502 refusal). The match asserts
    # that invariant — a regression would crash loudly rather than silently.
    :handled =
      maybe_dispatch_streaming_ssl(
        ssl_socket,
        client_ip,
        tenant_id,
        user_id,
        auth_info,
        host,
        port
      )

    close_connection(ssl_socket, inbound_id, :normal, conn_stats)
  end

  # FR-019a: HTTP/1.1 inside a TLS-terminated CONNECT-MITM tunnel uses the same
  # byte-faithful dispatch rules as plaintext HTTP/1.1. Auth has already happened
  # on the outer CONNECT request, so `auth_info` already carries `tenant_id` and
  # we only need to consult PathSelector. Returns `:handled` when the byte-faithful
  # path took ownership of the SSL socket, `:continue` when the caller should fall
  # through to the existing parse-reserialize path.
  defp maybe_dispatch_streaming_ssl(
         ssl_socket,
         _client_ip,
         nil,
         _user_id,
         _auth_info,
         _host,
         _port
       ) do
    # No tenant context inside the MITM tunnel. Legacy parse-reserialize
    # forwarding was removed (feature 024), so there is no fall-through. This
    # is unreachable under normal auth (the outer CONNECT already resolved the
    # tenant) and measured zero in the legacy-removal soak — refuse.
    send_ssl_error_response(ssl_socket, 502, "Bad Gateway")
    :handled
  end

  defp maybe_dispatch_streaming_ssl(
         ssl_socket,
         client_ip,
         tenant_id,
         user_id,
         auth_info,
         connect_host,
         connect_port
       ) do
    case ReactiveProxy.Proxy.Streaming.PathSelector.select_streaming(:http1, tenant_id, []) do
      :legacy ->
        # Defensive: PathSelector never returns `:legacy` for `:http1` inbound
        # (h2c rides streaming; protocol_mismatch is bridged). Legacy forwarding
        # is removed — refuse rather than fall through.
        send_ssl_error_response(ssl_socket, 502, "Bad Gateway")
        :handled

      {:streaming, %{codec: :h1} = decision} ->
        Logger.debug(
          "[streaming] dispatching HTTPS HTTP/1.1 inside CONNECT-MITM tunnel from #{client_ip} (tenant=#{tenant_id}, target=#{connect_host}:#{connect_port})"
        )

        :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])

        case :ssl.recv(ssl_socket, 0, 30_000) do
          {:ok, initial_data} ->
            streaming_auth_info =
              auth_info
              |> Map.take([
                :method,
                :ip,
                :tenant_id,
                :display_name,
                :inbound_connection_id,
                # See plaintext path: BFF needs these for the rule engine.
                :rule_version,
                :mock_version,
                :spy_version,
                # Internal-token replays may opt out of being recorded.
                :record_exchange
              ])
              |> Map.put(:proxy_user_id, user_id)

            ctx = %{
              decision: {:streaming, %{decision | transport: :tls}},
              tenant_id: tenant_id,
              client_ip: client_ip,
              auth_info: streaming_auth_info,
              inbound_connection_id: Map.get(streaming_auth_info, :inbound_connection_id)
            }

            result =
              ReactiveProxy.Proxy.Streaming.Forwarder.handle_connection(
                ssl_socket,
                ctx,
                initial_data: initial_data,
                upstream_authority: {connect_host, connect_port}
              )

            case result do
              :ok ->
                :handled

              :hijacked ->
                # WebSocket (wss) upgrade: the streaming pool path handed the
                # SSL socket to WebSocketRelay (T104). Ownership is gone —
                # the caller must NOT close or re-dispatch it.
                :handled

              {:error, reason} ->
                Logger.warning(
                  "[streaming] HTTPS forward error (tenant=#{tenant_id}): #{inspect(reason)}"
                )

                :handled
            end

          {:error, :closed} ->
            :handled

          {:error, reason} ->
            Logger.warning(
              "[streaming] HTTPS initial recv failed (tenant=#{tenant_id}): #{inspect(reason)}"
            )

            :handled
        end
    end
  end

  defp handle_fully_mocked_ssl_requests(
         ssl_socket,
         host,
         port,
         client_ip,
         mock_mock_id,
         auth_info
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)

    case parse_ssl_request(ssl_socket, client_ip, tenant_id, host) do
      {:ok, request_data} ->
        Logger.info(
          "🎭 MOCKED HTTPS REQUEST: #{request_data.method} #{inspect(request_data.uri)} (using mock ID: #{mock_mock_id})"
        )

        # Always use the mock request ID from the CONNECT header
        # The actual request might not have the header, so we use the one from CONNECT
        handle_mocked_ssl_request_with_id(
          ssl_socket,
          mock_mock_id,
          host,
          port,
          client_ip,
          auth_info
        )

      {:error, :closed} ->
        Logger.debug("SSL connection closed by client for mocked #{host}")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        close_connection(ssl_socket, inbound_id, :normal)

      {:error, :timeout} ->
        # Idle connection timeout - browser connection pooling
        Logger.debug("SSL connection idle timeout for mocked #{host} (browser connection pool)")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        close_connection(ssl_socket, inbound_id, :idle_timeout)

      {:error, {:invalid_request, raw_data}} ->
        # Log a sample of the invalid data for debugging
        sample = String.slice(raw_data || "", 0, 200)
        Logger.warning("Invalid request format for mocked #{host}: #{inspect(sample)}")

        # Send a 400 Bad Request response before closing
        send_ssl_error_response(ssl_socket, 400, "Bad Request - Invalid HTTP Format")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        close_connection(ssl_socket, inbound_id, :normal)

      {:error, reason} ->
        Logger.error("Failed to parse SSL request for mocked #{host}: #{inspect(reason)}")
        send_ssl_error_response(ssl_socket, 400, "Bad Request")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        close_connection(ssl_socket, inbound_id, :normal)
    end
  end

  defp handle_mocked_ssl_request_with_id(ssl_socket, test_id, host, port, client_ip, auth_info) do
    Logger.info("🎭 Retrieving test response for ID: #{test_id}")

    tenant_id = Map.get(auth_info, :tenant_id)

    case TestExecutor.get_test_response(test_id, tenant_id) do
      {:ok, test_response} ->
        # Create a Response from the test data
        response = TestExecutor.create_response(test_response)

        Logger.info(
          "✅ Returning test HTTPS response: #{response.status} (no upstream connection)"
        )

        # Send the test response through SSL socket
        send_ssl_response_to_client(ssl_socket, response)

        # Continue handling more requests on this SSL connection
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)

      {:error, :test_disabled} ->
        Logger.warning("❌ Test failed - test disabled: #{test_id}")

        error_response =
          TestExecutor.create_error_response(404, "Test is disabled", test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)

      {:error, :not_a_mock} ->
        Logger.warning("❌ Test failed - not a mock test: #{test_id}")

        error_response =
          TestExecutor.create_error_response(404, "Test is not a mock type", test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)

      {:error, :test_not_found} ->
        Logger.warning("❌ Test not found: #{test_id}")

        error_response =
          TestExecutor.create_error_response(404, "Test not found", test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)

      {:error, reason} ->
        Logger.error("❌ Test failed with error: #{inspect(reason)}")

        error_response =
          TestExecutor.create_error_response(500, "Test execution failed", test_id)

        send_ssl_response_to_client(ssl_socket, error_response)

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)
    end
  end

  defp fallback_to_tunnel(client_socket, host, port, tenant_id, client_ip, inbound_id) do
    # Fall back to simple tunneling if SSL termination fails
    Logger.debug("Falling back to simple tunnel for #{host}:#{port}")

    # Ensure client socket is in passive mode before tunnel_data takes over
    # (it may be in active mode from a prior SSL handshake attempt)
    :inet.setopts(client_socket, [{:active, false}])

    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false], 30_000) do
      {:ok, upstream_socket} ->
        Logger.debug("Connected to upstream #{host}:#{port}, starting tunnel")
        tunnel_data(client_socket, upstream_socket, tenant_id, host, inbound_id)

      {:error, tunnel_reason} ->
        Logger.error("Failed to connect to upstream #{host}:#{port}: #{inspect(tunnel_reason)}")

        # Track failed fallback connection
        if tenant_id && client_ip do
          :telemetry.execute(
            [:reactive_proxy, :passthrough, :fallback],
            %{count: 1},
            %{
              tenant_id: tenant_id,
              host: host,
              port: port,
              client_ip: client_ip,
              timestamp: System.system_time(:millisecond),
              reason: :upstream_connection_failed
            }
          )
        end

        close_connection(client_socket, inbound_id, :upstream_connection_failed)
    end
  end

  defp downcase_request_headers(%{headers: headers} = request_data)
       when is_list(headers) or is_map(headers) do
    normalized =
      Enum.reduce(headers, %{}, fn {k, v}, acc ->
        Map.put_new(acc, String.downcase(to_string(k)), v)
      end)

    %{request_data | headers: normalized}
  end

  defp downcase_request_headers(request_data), do: request_data

  defp send_to_socket(socket, data) when is_port(socket) do
    :gen_tcp.send(socket, data)
  end

  defp send_to_socket(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    :ssl.send(socket, data)
  end

  defp close_socket(socket) when is_port(socket) do
    release_tenant_slot_if_claimed()
    :gen_tcp.close(socket)
  end

  defp close_socket(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    release_tenant_slot_if_claimed()
    :ssl.close(socket)
  end

  # Close socket and record inbound connection close if inbound_id is known
  defp close_connection(socket, inbound_id, reason, stats \\ %{})

  defp close_connection(socket, nil, _reason, _stats), do: close_socket(socket)

  defp close_connection(socket, inbound_id, reason, stats) do
    ConnectionRecorder.record_inbound_close(inbound_id, reason, stats)
    close_socket(socket)
  end

  # --- Inbound connection stats (pure accumulator) ---

  defp auth_method_to_string(nil), do: nil
  defp auth_method_to_string("unknown"), do: nil
  defp auth_method_to_string(method) when is_atom(method), do: Atom.to_string(method)
  defp auth_method_to_string(method) when is_binary(method), do: method

  # Tenant connection quota helpers
  # Track claimed tenant in process dictionary to ensure one claim per connection
  @tenant_slot_key :claimed_tenant_id

  defp maybe_claim_tenant_slot(nil), do: :ok

  defp maybe_claim_tenant_slot(tenant_id) do
    # Check if we've already claimed a slot for this connection (keep-alive reuse)
    case Process.get(@tenant_slot_key) do
      nil ->
        # First authentication on this connection, try to claim a slot
        case ConnectionAdmission.claim_tenant_slot(tenant_id) do
          :ok ->
            Process.put(@tenant_slot_key, tenant_id)
            :ok

          {:error, :tenant_quota_exceeded} = error ->
            error
        end

      ^tenant_id ->
        # Already claimed for this tenant (keep-alive), allow
        :ok

      _other_tenant ->
        # Different tenant on same connection (unusual but possible)
        # Release old slot and claim new one
        release_tenant_slot_if_claimed()

        case ConnectionAdmission.claim_tenant_slot(tenant_id) do
          :ok ->
            Process.put(@tenant_slot_key, tenant_id)
            :ok

          {:error, :tenant_quota_exceeded} = error ->
            error
        end
    end
  end

  defp release_tenant_slot_if_claimed do
    case Process.get(@tenant_slot_key) do
      nil ->
        :ok

      tenant_id ->
        ConnectionAdmission.release_tenant_slot(tenant_id)
        Process.delete(@tenant_slot_key)
        :ok
    end
  end

  # Update connection type using connection_id from Logger metadata
  defp update_connection_type(conn_type) do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.set_type(conn_id, conn_type)
    end
  end

  # Touch connection activity using connection_id from Logger metadata
  defp touch_connection_activity do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.touch(conn_id)
    end
  end

  # Register a protocol-aware shutdown target for the current connection.
  # See ConnectionTracker.set_shutdown_target/2 for the accepted shapes.
  defp set_connection_shutdown_target(target) do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.set_shutdown_target(conn_id, target)
    end
  end

  # Returns true if HttpProxyServer.terminate/2 has been entered. Used by
  # HTTP/1.1 and HTTPS keep-alive loops to bail out before reading the next
  # request from a persistent connection during graceful shutdown.
  defp shutting_down? do
    :persistent_term.get({__MODULE__, :shutting_down}, false)
  end

  # --- Inbound connection recording ---

  # Record inbound connection open + TLS info after successful SSL handshake
  defp record_inbound_connection_open(
         ssl_socket,
         cert_file,
         host,
         port,
         client_ip,
         tenant_id,
         handshake_duration_us,
         auth_method
       ) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = get_socket_peername_port(ssl_socket)

    # Extract TLS info inline (fast, ~1-5μs)
    tls_info = TlsInfoExtractor.extract_tls_info(ssl_socket)
    alpn = TlsInfoExtractor.extract_alpn_protocol(ssl_socket)

    # Extract proxy cert info (cached, ~1μs after first call)
    proxy_cert = TlsInfoExtractor.extract_proxy_cert_info(cert_file)

    # Determine connection type based on ALPN
    conn_type = if alpn == "h2", do: :http2, else: :https

    auth_method = auth_method_to_string(auth_method)

    inbound_id =
      ConnectionRecorder.record_inbound_open(
        %{
          connection_id: connection_id,
          connection_type: conn_type,
          client_ip: client_ip,
          client_port: client_port,
          target_host: host,
          target_port: port,
          tenant_id: tenant_id,
          alpn_protocol: alpn,
          handshake_duration_us: handshake_duration_us,
          auth_method: auth_method
        }
        |> Map.merge(tls_info)
        |> Map.merge(proxy_cert)
      )

    inbound_id
  end

  # Record an inbound TCP connection from the streaming dispatch path.
  # The parse-reserialize handler records inbound from
  # `handle_http_request`, but the streaming codec path bypasses that
  # handler entirely — so without this call the http_exchange row's
  # `inbound_connection_id` stays nil for every streaming-path exchange
  # (FR-033a). If the streaming forwarder later hands the connection back,
  # the dispatch site carries this id in the `{:fallback, raw_bytes, id}`
  # tuple so the parse-reserialize handler reuses it.
  defp record_inbound_for_streaming(socket, client_ip, tenant_id, auth_info) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = get_socket_peername_port(socket)
    auth_method = Map.get(auth_info, :method)

    ConnectionRecorder.record_inbound_open(%{
      connection_id: connection_id,
      connection_type: :http,
      client_ip: client_ip,
      client_port: client_port,
      target_host: nil,
      target_port: nil,
      tenant_id: tenant_id,
      auth_method: auth_method_to_string(auth_method)
    })
  rescue
    e ->
      Logger.error("[streaming] failed to record inbound connection: #{inspect(e)}")
      nil
  end

  # Record a plain HTTP inbound connection (no TLS info).
  # Only records once per connection (skips if already recorded via previous call).
  # Uses auth_info to check for existing inbound_connection_id (set on first
  # auth, or threaded in by `do_handle_http1_connection_parse/5` on the
  # streaming `{:fallback, raw_bytes, id}` handoff).
  # Returns the inbound_connection_id (newly recorded or existing).
  defp maybe_record_plain_http_connection(socket, request_data, tenant_id) do
    case get_in(request_data, [:auth_info, :inbound_connection_id]) do
      nil ->
        connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
        {client_port, _} = get_socket_peername_port(socket)

        auth_method = get_in(request_data, [:auth_info, :method])

        id =
          ConnectionRecorder.record_inbound_open(%{
            connection_id: connection_id,
            connection_type: :http,
            client_ip: request_data.client_ip,
            client_port: client_port,
            target_host: nil,
            target_port: nil,
            tenant_id: tenant_id,
            auth_method: auth_method_to_string(auth_method)
          })

        id

      existing_id ->
        existing_id
    end
  end

  defp get_socket_peername_port(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    case :ssl.peername(socket) do
      {:ok, {_ip, port}} -> {port, :ok}
      _ -> {nil, :error}
    end
  end

  defp get_socket_peername_port(socket) when is_port(socket) do
    case :inet.peername(socket) do
      {:ok, {_ip, port}} -> {port, :ok}
      _ -> {nil, :error}
    end
  end

  # Get peername from either TCP or SSL socket
  defp get_socket_peername(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    :ssl.peername(socket)
  end

  defp get_socket_peername(socket) do
    :inet.peername(socket)
  end

  # Chunk size for streaming file-backed mock responses to the client (used by
  # the kept CONNECT/MITM mock-response sender via `send_ssl_response_to_client`).
  @file_stream_chunk_size 64 * 1024

  defp stream_file_chunked(socket, file_path, send_fn) do
    case File.open(file_path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          stream_file_chunks_chunked(file, socket, send_fn)
          # Send final chunk (0-length) to signal end
          send_fn.(socket, "0\r\n\r\n")
        after
          File.close(file)
        end

      {:error, reason} ->
        Logger.error(
          "[HttpProxyServer] Failed to open file for streaming: #{file_path}, reason: #{inspect(reason)}"
        )

        # Send empty terminator on error
        send_fn.(socket, "0\r\n\r\n")
    end
  end

  defp stream_file_chunks_chunked(file, socket, send_fn) do
    case IO.binread(file, @file_stream_chunk_size) do
      :eof ->
        :ok

      {:error, reason} ->
        Logger.error("[HttpProxyServer] Error reading file chunk: #{inspect(reason)}")
        :ok

      data when is_binary(data) ->
        # Send chunk in HTTP chunked format: <size in hex>\r\n<data>\r\n
        chunk_size = byte_size(data)
        chunk = [Integer.to_string(chunk_size, 16), "\r\n", data, "\r\n"]
        send_fn.(socket, chunk)
        stream_file_chunks_chunked(file, socket, send_fn)
    end
  end

  defp send_error_response(socket, status_code, status_text) do
    send_error_response(socket, status_code, status_text, %{})
  end

  # New function with headers support
  defp send_error_response(socket, status_code, status_text, headers) do
    send_error_response(socket, status_code, status_text, headers, nil)
  end

  # Full function with error details
  defp send_error_response(socket, status_code, status_text, headers, error_reason) do
    # Send detailed error body for client and server errors that we handle
    detailed_error_codes = [400, 413, 414, 431, 408, 502, 504, 507]

    if error_reason && status_code in detailed_error_codes do
      # Format error body based on Accept header
      {content_type, format} = determine_error_content_type(headers)
      body = format_error_body(status_code, status_text, error_reason, format)
      body_size = byte_size(body)

      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Type: #{content_type}; charset=utf-8\r\n" <>
          "Content-Length: #{body_size}\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n" <>
          body

      send_to_socket(socket, response)
    else
      # No error details or unsupported code, send empty response
      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Length: 0\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n"

      send_to_socket(socket, response)
    end
  end

  # Single-process CONNECT tunnel: both sockets owned by the handler process.
  # No spawning, no socket transfer, no ETS — just a unified receive loop.
  # At 2000 concurrent tunnels: 2000 processes instead of 6000.
  defp tunnel_data(client_socket, upstream_socket, tenant_id, host, inbound_id) do
    # Both sockets already controlled by self() — no transfer needed.
    tunnel_set_active(client_socket)
    tunnel_set_active(upstream_socket)

    tunnel_timeout = get_inbound_timeout(:tunnel_idle_timeout_ms, 600_000)

    {bytes_sent, bytes_received, reason} =
      unified_tunnel_loop(client_socket, upstream_socket, tunnel_timeout, 0, 0)

    # Track bytes if we have tenant_id and host
    if tenant_id && host && (bytes_sent > 0 || bytes_received > 0) do
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: host,
        bytes_sent: bytes_sent,
        bytes_received: bytes_received
      })
    end

    # Record inbound connection close with byte stats
    if inbound_id do
      close_reason = if reason == :timeout, do: :idle_timeout, else: :normal

      ConnectionRecorder.record_inbound_close(inbound_id, close_reason, %{
        bytes_sent: bytes_sent,
        bytes_received: bytes_received,
        tenant_id: tenant_id
      })
    end

    # Close both sockets (handles both TCP and SSL)
    close_tunnel_socket(client_socket)
    close_tunnel_socket(upstream_socket)

    if reason == :timeout, do: :timeout, else: :ok
  end

  # Enable active mode on a socket (TCP or SSL)
  defp tunnel_set_active(socket) do
    case socket do
      s when is_tuple(s) and elem(s, 0) == :sslsocket -> :ssl.setopts(s, [{:active, 100}])
      s when is_port(s) -> :inet.setopts(s, [{:active, 100}])
    end
  end

  # Unified tunnel loop: handles messages from both client and upstream sockets
  # in a single process. Byte counts are simple integer accumulators.
  defp unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv) do
    receive do
      # Client → Upstream (TCP)
      {:tcp, ^client, data} ->
        case :gen_tcp.send(upstream, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent + byte_size(data),
              bytes_recv
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Upstream → Client (TCP)
      {:tcp, ^upstream, data} ->
        case :gen_tcp.send(client, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent,
              bytes_recv + byte_size(data)
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Re-enable active mode when either socket goes passive (TCP)
      {:tcp_passive, ^client} ->
        :inet.setopts(client, [{:active, 100}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      {:tcp_passive, ^upstream} ->
        :inet.setopts(upstream, [{:active, 100}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      # Connection closed (TCP)
      {:tcp_closed, _} ->
        {bytes_sent, bytes_recv, :normal}

      {:tcp_error, _, reason} ->
        {bytes_sent, bytes_recv, reason}

      # Client → Upstream (SSL)
      {:ssl, ^client, data} ->
        case send_to_tunnel_socket(upstream, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent + byte_size(data),
              bytes_recv
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Upstream → Client (SSL)
      {:ssl, ^upstream, data} ->
        case send_to_tunnel_socket(client, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent,
              bytes_recv + byte_size(data)
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Re-enable active mode when either socket goes passive (SSL)
      {:ssl_passive, ^client} ->
        :ssl.setopts(client, [{:active, 100}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      {:ssl_passive, ^upstream} ->
        :ssl.setopts(upstream, [{:active, 100}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      # Connection closed (SSL)
      {:ssl_closed, _} ->
        {bytes_sent, bytes_recv, :normal}

      {:ssl_error, _, reason} ->
        {bytes_sent, bytes_recv, reason}
    after
      timeout ->
        {bytes_sent, bytes_recv, :timeout}
    end
  end

  # Send data to either a TCP or SSL socket
  defp send_to_tunnel_socket(socket, data) do
    case socket do
      s when is_tuple(s) and elem(s, 0) == :sslsocket -> :ssl.send(s, data)
      s when is_port(s) -> :gen_tcp.send(s, data)
    end
  end

  # Close either a TCP or SSL socket
  defp close_tunnel_socket(socket) do
    case socket do
      s when is_tuple(s) and elem(s, 0) == :sslsocket -> :ssl.close(s)
      s when is_port(s) -> :gen_tcp.close(s)
    end
  end

  # UNUSED:   defp record_request(request_data, url, user_id \\ nil, auth_info \\ %{}) do
  # UNUSED:     # Extract query parameters from URL and get clean URL
  # UNUSED:     {query_params, clean_url} = extract_query_params_and_clean_url(url)
  # UNUSED:
  # UNUSED:     # Apply redaction to headers and query params before storage
  # UNUSED:     redacted_headers = ReactiveProxy.DataRedactor.redact_headers(request_data.headers)
  # UNUSED:     redacted_query_params = ReactiveProxy.DataRedactor.redact_query_params(query_params)
  # UNUSED:
  # UNUSED:     # Create a unique record ID for body storage
  # UNUSED:     record_id = Uniq.UUID.uuid7()
  # UNUSED:
  # UNUSED:     # Handle body storage using the new system
  # UNUSED:     body_storage_result =
  # UNUSED:       case request_data.body do
  # UNUSED:         nil ->
  # UNUSED:           create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:         "" ->
  # UNUSED:           create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:         body when is_binary(body) ->
  # UNUSED:           # Apply redaction to body before storage
  # UNUSED:           redacted_body = ReactiveProxy.DataRedactor.redact_body(body)
  # UNUSED:
  # UNUSED:           content_type =
  # UNUSED:             ReactiveProxy.ContentTypeDetector.detect_content_type(redacted_headers, redacted_body)
  # UNUSED:
  # UNUSED:           ReactiveProxy.BodyStorage.store_body(
  # UNUSED:             redacted_body,
  # UNUSED:             content_type,
  # UNUSED:             record_id,
  # UNUSED:             redacted_headers
  # UNUSED:           )
  # UNUSED:
  # UNUSED:         other ->
  # UNUSED:           # Convert other types to string
  # UNUSED:           body_string = inspect(other)
  # UNUSED:           ReactiveProxy.BodyStorage.store_body(body_string, "text/plain", record_id, %{})
  # UNUSED:       end
  # UNUSED:
  # UNUSED:     attrs =
  # UNUSED:       case body_storage_result do
  # UNUSED:         {:ok, storage_result} ->
  # UNUSED:           storage_attrs = convert_storage_result_to_db_attrs(storage_result)
  # UNUSED:
  # UNUSED:           %{
  # UNUSED:             method: request_data.method,
  # UNUSED:             url: clean_url,
  # UNUSED:             headers: redacted_headers,
  # UNUSED:             query_params: redacted_query_params,
  # UNUSED:             client_ip: request_data.client_ip,
  # UNUSED:             user_agent: Map.get(redacted_headers, "User-Agent"),
  # UNUSED:             requested_at: DateTime.utc_now(),
  # UNUSED:             user_id: user_id,
  # UNUSED:             auth_method: Map.get(auth_info, :method),
  # UNUSED:             auth_ip: Map.get(auth_info, :ip)
  # UNUSED:           }
  # UNUSED:           |> Map.merge(storage_attrs)
  # UNUSED:
  # UNUSED:         {:error, reason} ->
  # UNUSED:           # Fallback to empty body if storage fails
  # UNUSED:           Logger.error("Body storage failed for request: #{inspect(reason)}")
  # UNUSED:
  # UNUSED:           %{
  # UNUSED:             method: request_data.method,
  # UNUSED:             url: clean_url,
  # UNUSED:             headers: redacted_headers,
  # UNUSED:             query_params: redacted_query_params,
  # UNUSED:             text_body: "[Body storage error: #{inspect(reason)}]",
  # UNUSED:             binary_body: nil,
  # UNUSED:             body_file_path: nil,
  # UNUSED:             content_type: "text/plain",
  # UNUSED:             body_size: 0,
  # UNUSED:             storage_type: :inline_text,
  # UNUSED:             is_truncated: false,
  # UNUSED:             client_ip: request_data.client_ip,
  # UNUSED:             user_agent: Map.get(request_data.headers, "User-Agent"),
  # UNUSED:             requested_at: DateTime.utc_now(),
  # UNUSED:             user_id: user_id,
  # UNUSED:             auth_method: Map.get(auth_info, :method),
  # UNUSED:             auth_ip: Map.get(auth_info, :ip)
  # UNUSED:           }
  # UNUSED:       end
  # UNUSED:
  # UNUSED:     case HttpExchange.create(attrs) do
  # UNUSED:       {:ok, request} ->
  # UNUSED:         # Broadcast only the fields needed for table display
  # UNUSED:         # Avoid broadcasting the full request to prevent association loading
  # UNUSED:         request_for_broadcast = %{
  # UNUSED:           id: request.id,
  # UNUSED:           method: request.method,
  # UNUSED:           url: request.url,
  # UNUSED:           requested_at: request.requested_at,
  # UNUSED:           body_size: Map.get(request, :body_size, 0),
  # UNUSED:           storage_type: Map.get(request, :storage_type),
  # UNUSED:           is_truncated: Map.get(request, :is_truncated, false)
  # UNUSED:         }
  # UNUSED:
  # UNUSED:         Phoenix.PubSub.broadcast(
  # UNUSED:           ReactiveProxy.PubSub,
  # UNUSED:           "proxy:requests",
  # UNUSED:           {:new_request, request_for_broadcast}
  # UNUSED:         )
  # UNUSED:
  # UNUSED:         {:ok, request}
  # UNUSED:
  # UNUSED:       error ->
  # UNUSED:         error
  # UNUSED:     end
  # UNUSED:   end

  # UNUSED:   defp record_failed_response_async(
  # UNUSED:          request_id,
  # UNUSED:          request_data,
  # UNUSED:          error_reason,
  # UNUSED:          response_time_us,
  # UNUSED:          user_id \\ nil,
  # UNUSED:          formatted_body \\ nil,
  # UNUSED:          content_type \\ nil,
  # UNUSED:          status_code \\ nil
  # UNUSED:        ) do
  # UNUSED:     Task.start(fn ->
  # UNUSED:       try do
  # UNUSED:         # Create a unique record ID for body storage
  # UNUSED:         record_id = Uniq.UUID.uuid7()
  # UNUSED:
  # UNUSED:         # Use the formatted body if provided, otherwise fall back to plain text
  # UNUSED:         {body_to_store, content_type_to_store} =
  # UNUSED:           if formatted_body && content_type do
  # UNUSED:             {formatted_body, content_type}
  # UNUSED:           else
  # UNUSED:             # Fallback to plain text error message
  # UNUSED:             formatted_reason = format_error_reason(error_reason)
  # UNUSED:
  # UNUSED:             error_message = """
  # UNUSED:             Bad Gateway
  # UNUSED:
  # UNUSED:             The proxy server encountered an error while processing your request.
  # UNUSED:
  # UNUSED:             #{formatted_reason}
  # UNUSED:             """
  # UNUSED:
  # UNUSED:             {error_message, "text/plain"}
  # UNUSED:           end
  # UNUSED:
  # UNUSED:         # Store error message using new body storage system
  # UNUSED:         {:ok, storage_result} =
  # UNUSED:           ReactiveProxy.BodyStorage.store_body(body_to_store, content_type_to_store, record_id, %{})
  # UNUSED:
  # UNUSED:         storage_attrs = convert_storage_result_to_db_attrs(storage_result)
  # UNUSED:
  # UNUSED:         attrs =
  # UNUSED:           %{
  # UNUSED:             request_id: request_id,
  # UNUSED:             # Use provided status code or default to 502 Bad Gateway
  # UNUSED:             status_code: status_code || 502,
  # UNUSED:             headers: %{"x-proxy-error" => "upstream_connection_failed"},
  # UNUSED:             response_time_us: response_time_us,
  # UNUSED:             # Assume max retries were attempted
  # UNUSED:             retry_count: 0,
  # UNUSED:             responded_at: DateTime.utc_now()
  # UNUSED:           }
  # UNUSED:           |> Map.merge(storage_attrs)
  # UNUSED:
  # UNUSED:         case ReactiveProxy.Proxy.ProxyResponse.create(attrs) do
  # UNUSED:           {:ok, response} ->
  # UNUSED:             Logger.debug("Failed response recorded successfully: #{response.id}")
  # UNUSED:
  # UNUSED:             # Broadcast the failed response with request data to update the UI
  # UNUSED:             Phoenix.PubSub.broadcast(
  # UNUSED:               ReactiveProxy.PubSub,
  # UNUSED:               "proxy:responses",
  # UNUSED:               {:new_response, request_id, request_data, response, user_id}
  # UNUSED:             )
  # UNUSED:
  # UNUSED:           {:error, reason} ->
  # UNUSED:             Logger.error("Failed to record failed response: #{inspect(reason)}")
  # UNUSED:         end
  # UNUSED:       rescue
  # UNUSED:         error ->
  # UNUSED:           Logger.error("Error in record_failed_response_async: #{inspect(error)}")
  # UNUSED:       end
  # UNUSED:     end)
  # UNUSED:   end

  # UNUSED:   defp record_response_async(
  # UNUSED:          request_id,
  # UNUSED:          request_data,
  # UNUSED:          response,
  # UNUSED:          response_time_us,
  # UNUSED:          retry_count,
  # UNUSED:          user_id \\ nil
  # UNUSED:        ) do
  # UNUSED:     Task.start(fn ->
  # UNUSED:       try do
  # UNUSED:         # Create a unique record ID for body storage
  # UNUSED:         record_id = Uniq.UUID.uuid7()
  # UNUSED:
  # UNUSED:         # Normalize headers - keep Set-Cookie headers as separate entries
  # UNUSED:         normalized_headers =
  # UNUSED:           Map.new(response.headers, fn
  # UNUSED:             {"set-cookie", values} when is_list(values) ->
  # UNUSED:               # For Set-Cookie, keep as list - each cookie must be a separate header
  # UNUSED:               {"set-cookie", values}
  # UNUSED:
  # UNUSED:             {key, value} when is_list(value) ->
  # UNUSED:               # For other headers, join with comma (standard HTTP header combining)
  # UNUSED:               {key, Enum.join(value, ", ")}
  # UNUSED:
  # UNUSED:             {key, value} ->
  # UNUSED:               {key, to_string(value)}
  # UNUSED:           end)
  # UNUSED:
  # UNUSED:         # Apply redaction to headers before storage
  # UNUSED:         redacted_headers = ReactiveProxy.DataRedactor.redact_headers(normalized_headers)
  # UNUSED:
  # UNUSED:         # Handle body storage using the new system
  # UNUSED:         body_storage_result =
  # UNUSED:           case response.body do
  # UNUSED:             nil ->
  # UNUSED:               create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:             "" ->
  # UNUSED:               create_empty_body_storage_result()
  # UNUSED:
  # UNUSED:             body when is_binary(body) ->
  # UNUSED:               # Apply redaction to body before storage
  # UNUSED:               redacted_body = ReactiveProxy.DataRedactor.redact_body(body)
  # UNUSED:
  # UNUSED:               content_type =
  # UNUSED:                 ReactiveProxy.ContentTypeDetector.detect_content_type(
  # UNUSED:                   redacted_headers,
  # UNUSED:                   redacted_body
  # UNUSED:                 )
  # UNUSED:
  # UNUSED:               ReactiveProxy.BodyStorage.store_body(
  # UNUSED:                 redacted_body,
  # UNUSED:                 content_type,
  # UNUSED:                 record_id,
  # UNUSED:                 redacted_headers
  # UNUSED:               )
  # UNUSED:
  # UNUSED:             body when is_map(body) or is_list(body) ->
  # UNUSED:               json_body = Jason.encode!(body)
  # UNUSED:               # Apply redaction to JSON body
  # UNUSED:               redacted_json = ReactiveProxy.DataRedactor.redact_body(json_body)
  # UNUSED:               ReactiveProxy.BodyStorage.store_body(redacted_json, "application/json", record_id, %{})
  # UNUSED:
  # UNUSED:             body ->
  # UNUSED:               body_string = to_string(body)
  # UNUSED:               # Apply redaction to string body
  # UNUSED:               redacted_string = ReactiveProxy.DataRedactor.redact_body(body_string)
  # UNUSED:               ReactiveProxy.BodyStorage.store_body(redacted_string, "text/plain", record_id, %{})
  # UNUSED:           end
  # UNUSED:
  # UNUSED:         attrs =
  # UNUSED:           case body_storage_result do
  # UNUSED:             {:ok, storage_result} ->
  # UNUSED:               storage_attrs = convert_storage_result_to_db_attrs(storage_result)
  # UNUSED:
  # UNUSED:               %{
  # UNUSED:                 request_id: request_id,
  # UNUSED:                 status_code: response.status,
  # UNUSED:                 headers: redacted_headers,
  # UNUSED:                 response_time_us: response_time_us,
  # UNUSED:                 retry_count: retry_count,
  # UNUSED:                 responded_at: DateTime.utc_now(),
  # UNUSED:                 user_id: user_id
  # UNUSED:               }
  # UNUSED:               |> Map.merge(storage_attrs)
  # UNUSED:
  # UNUSED:             {:error, reason} ->
  # UNUSED:               # Fallback to empty body if storage fails
  # UNUSED:               Logger.error("Body storage failed for response: #{inspect(reason)}")
  # UNUSED:
  # UNUSED:               %{
  # UNUSED:                 request_id: request_id,
  # UNUSED:                 status_code: response.status,
  # UNUSED:                 headers: redacted_headers,
  # UNUSED:                 text_body: "[Body storage error: #{inspect(reason)}]",
  # UNUSED:                 binary_body: nil,
  # UNUSED:                 body_file_path: nil,
  # UNUSED:                 content_type: "text/plain",
  # UNUSED:                 body_size: 0,
  # UNUSED:                 storage_type: :inline_text,
  # UNUSED:                 is_truncated: false,
  # UNUSED:                 response_time_us: response_time_us,
  # UNUSED:                 retry_count: retry_count,
  # UNUSED:                 responded_at: DateTime.utc_now(),
  # UNUSED:                 user_id: user_id
  # UNUSED:               }
  # UNUSED:           end
  # UNUSED:
  # UNUSED:         case ReactiveProxy.Proxy.ProxyResponse.create(attrs) do
  # UNUSED:           {:ok, response} ->
  # UNUSED:             Logger.debug("Response recorded successfully: #{response.id}")
  # UNUSED:
  # UNUSED:             # Broadcast the response with request data to avoid database queries
  # UNUSED:             Phoenix.PubSub.broadcast(
  # UNUSED:               ReactiveProxy.PubSub,
  # UNUSED:               "proxy:responses",
  # UNUSED:               {:new_response, request_id, request_data, response, user_id}
  # UNUSED:             )
  # UNUSED:
  # UNUSED:           {:error, reason} ->
  # UNUSED:             Logger.error("Failed to record response: #{inspect(reason)}")
  # UNUSED:         end
  # UNUSED:       rescue
  # UNUSED:         error ->
  # UNUSED:           Logger.error("Error in record_response_async: #{inspect(error)}")
  # UNUSED:       end
  # UNUSED:     end)
  # UNUSED:   end

  # Removed record_connect_response_async and record_connection_failure_async
  # We don't record CONNECT requests/responses anymore since they're just tunnel setup

  defp get_client_ip(socket) do
    case get_socket_peername(socket) do
      {:ok, {ip, _port}} ->
        ip |> :inet.ntoa() |> to_string()

      {:error, _reason} ->
        "unknown"
    end
  end

  # Parse PROXY protocol v1 header
  # Format: PROXY TCP4 <src_ip> <dst_ip> <src_port> <dst_port>\r\n
  defp read_proxy_protocol_header(socket) do
    # Read just enough to check for "PROXY " (6 bytes)
    case :gen_tcp.recv(socket, 6, 100) do
      {:ok, <<"PROXY ">>} ->
        # It's a PROXY header, read the rest of the line
        case read_proxy_line(socket) do
          {:ok, line} ->
            parse_proxy_v1_header(line)

          {:error, _} ->
            {:error, :invalid_proxy_header}
        end

      {:ok, _other} ->
        # Not a PROXY header - this is a problem because we consumed data
        # In production with proxy_proto handler, ALL connections should have it
        Logger.warning("Expected PROXY protocol header but got regular data")
        {:error, :no_proxy_header}

      {:error, :timeout} ->
        # No data available quickly, assume no PROXY header
        {:error, :no_proxy_header}

      {:error, _reason} ->
        {:error, :no_proxy_header}
    end
  end

  defp read_proxy_line(socket) do
    # Read until we find \r\n
    read_proxy_line_acc(socket, <<>>)
  end

  defp read_proxy_line_acc(socket, acc) do
    case :gen_tcp.recv(socket, 1, 1000) do
      {:ok, <<"\r">>} ->
        case :gen_tcp.recv(socket, 1, 1000) do
          {:ok, <<"\n">>} ->
            {:ok, acc}

          _ ->
            {:error, :invalid_line_ending}
        end

      {:ok, byte} ->
        read_proxy_line_acc(socket, <<acc::binary, byte::binary>>)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_proxy_v1_header(data) do
    # Parse: TCP4 <src_ip> <dst_ip> <src_port> <dst_port>\r\n
    case String.split(data, [" ", "\r\n"], parts: 6) do
      ["TCP4", src_ip, _dst_ip, _src_port, _dst_port | _] ->
        Logger.debug("PROXY protocol v1: Client IP #{src_ip}")
        {:ok, src_ip}

      ["TCP6", src_ip, _dst_ip, _src_port, _dst_port | _] ->
        Logger.debug("PROXY protocol v1 (IPv6): Client IP #{src_ip}")
        {:ok, src_ip}

      _ ->
        Logger.warning("Invalid PROXY protocol header format")
        {:error, :invalid_proxy_header}
    end
  end

  # SSL-specific helper functions

  # Parse SSL request from socket
  # IMPORTANT: Socket must be in :http_bin packet mode before calling this function
  # to ensure paths and headers are returned as binaries (not charlists)
  defp parse_ssl_request(ssl_socket, client_ip, tenant_id, request_host) do
    initial_timeout = get_inbound_timeout(:initial_request_timeout_ms, 30_000)

    case :ssl.recv(ssl_socket, 0, initial_timeout) do
      {:ok, {:http_request, method, uri, version}} ->
        parse_valid_http_request(
          ssl_socket,
          method,
          uri,
          version,
          client_ip,
          tenant_id,
          request_host
        )

      {:ok, {:http_header, _, _, _, _}} ->
        handle_header_instead_of_request(ssl_socket, client_ip)

      {:ok, {:http_error, raw_request}} ->
        handle_http_error_response(raw_request, client_ip)

      {:ok, raw_data} when is_binary(raw_data) ->
        Logger.warning("Received raw HTTP data, parsing manually")
        parse_complete_raw_http_request(raw_data, client_ip)

      {:error, :closed} ->
        {:error, :closed}

      {:error, :timeout} = error ->
        Logger.debug("SSL connection idle timeout (browser connection pool)")
        error

      error ->
        Logger.error("Failed to parse SSL request: #{inspect(error)}")
        error
    end
  end

  defp parse_valid_http_request(
         ssl_socket,
         method,
         uri,
         version,
         client_ip,
         tenant_id,
         request_host
       ) do
    :ssl.setopts(ssl_socket, [{:packet, :httph_bin}])

    with {:ok, headers} <- read_ssl_headers(ssl_socket),
         {:ok, body} <- read_ssl_body(ssl_socket, headers, tenant_id, request_host) do
      {:ok,
       %{
         method: to_string(method),
         uri: uri,
         version: version,
         headers: headers,
         body: body,
         client_ip: client_ip
       }}
    end
  end

  defp handle_header_instead_of_request(ssl_socket, client_ip) do
    Logger.warning("Received header instead of request line, resetting socket state")
    :ssl.setopts(ssl_socket, [{:packet, :raw}])

    case :ssl.recv(ssl_socket, 0, 1_000) do
      {:ok, raw_data} when is_binary(raw_data) ->
        parse_complete_raw_http_request(raw_data, client_ip)

      {:error, :closed} ->
        {:error, :closed}

      _ ->
        {:error, :invalid_request_state}
    end
  end

  defp handle_http_error_response(raw_request, client_ip) do
    raw_binary =
      if is_list(raw_request), do: :erlang.list_to_binary(raw_request), else: raw_request

    if http2_preface?(raw_binary) do
      Logger.error(
        "Received HTTP/2 preface data in HTTP/1.1 context - client protocol violation. " <>
          "ALPN did not negotiate h2 but client sent HTTP/2 data: #{inspect(raw_binary)}"
      )

      {:error, {:invalid_request, "HTTP/2 preface without ALPN negotiation"}}
    else
      Logger.warning("HTTP parser failed, attempting raw parse: #{inspect(raw_binary)}")
      parse_http_error_raw(raw_binary, client_ip)
    end
  end

  defp http2_preface?(data) do
    String.starts_with?(data, "SM") or String.contains?(data, "PRI * HTTP/2")
  end

  defp parse_http_error_raw(raw_binary, client_ip) do
    if String.contains?(raw_binary, "\r\n") do
      parse_complete_raw_http_request(raw_binary, client_ip)
    else
      parse_raw_http_request(raw_binary, client_ip)
    end
  end

  defp parse_raw_http_request(raw_request, client_ip) when is_binary(raw_request) do
    # Extract just the first line for parsing
    first_line =
      case String.split(raw_request, "\r\n", parts: 2) do
        [line | _] -> line
        _ -> raw_request
      end

    # Log suspicious data
    if String.contains?(first_line, "{") or String.contains?(first_line, "[") do
      Logger.error("JSON detected in request line: #{inspect(first_line)}")
      Logger.error("Full raw_request: #{inspect(raw_request)}")
      # If we detect JSON, this is likely not a request line at all
      # Try to find the actual request line earlier in the data
      {:error, {:invalid_request, raw_request}}
    else
      # Try to parse the raw HTTP request line
      case String.split(first_line, " ", parts: 3) do
        [method, path, version] ->
          # Check if version looks like HTTP
          if String.starts_with?(version, "HTTP") do
            # Valid HTTP request line - accept any method string
            request_data = %{
              method: method,
              uri: {:abs_path, path},
              version: {1, 1},
              headers: %{},
              body: "",
              client_ip: client_ip
            }

            {:ok, request_data}
          else
            Logger.warning(
              "Invalid HTTP version: #{inspect(version)} in request: #{inspect(first_line)}"
            )

            {:error, {:invalid_request, raw_request}}
          end

        _ ->
          Logger.warning("Invalid request line format: #{inspect(first_line)}")
          {:error, {:invalid_request, raw_request}}
      end
    end
  end

  defp parse_raw_http_request(raw_request, _client_ip) do
    {:error, {:invalid_request, raw_request}}
  end

  defp parse_complete_raw_http_request(raw_data, client_ip) when is_binary(raw_data) do
    # Split the raw data into lines
    lines = String.split(raw_data, "\r\n")

    case lines do
      [request_line | rest] ->
        # Parse the request line
        case String.split(request_line, " ", parts: 3) do
          [method, path, version] ->
            # Check if version looks like HTTP
            if String.starts_with?(version, "HTTP") do
              # Parse headers and body - accept any method as long as version is HTTP
              {headers, body} = parse_headers_and_body(rest)

              # Log if method looks suspicious
              if String.length(method) > 10 or String.contains?(method, "{") do
                Logger.error(
                  "Suspicious method detected: #{inspect(method)} for path: #{inspect(path)}"
                )
              end

              # Create request data structure
              request_data = %{
                method: method,
                uri: {:abs_path, path},
                version: parse_http_version(version),
                headers: headers,
                body: body,
                client_ip: client_ip
              }

              {:ok, request_data}
            else
              Logger.error("Invalid HTTP version in request line: #{request_line}")
              {:error, {:invalid_request, raw_data}}
            end

          _ ->
            Logger.error("Invalid request line: #{request_line}")
            {:error, {:invalid_request, raw_data}}
        end

      _ ->
        Logger.error("Empty or invalid HTTP request")
        {:error, {:invalid_request, raw_data}}
    end
  end

  defp parse_complete_raw_http_request(_raw_data, _client_ip) do
    {:error, :invalid_request}
  end

  defp parse_headers_and_body(lines) do
    parse_headers_and_body(lines, %{}, false)
  end

  defp parse_headers_and_body([], headers, _), do: {headers, ""}

  defp parse_headers_and_body(["" | rest], headers, false) do
    # Empty line marks end of headers
    body = Enum.join(rest, "\r\n")
    {headers, body}
  end

  defp parse_headers_and_body([line | rest], headers, false) do
    # Parse header line
    case String.split(line, ":", parts: 2) do
      [key, value] ->
        key = String.trim(key)
        value = String.trim(value)

        # HTTP/1.1 allows multiple headers with same name
        # Combine them with comma separator per RFC 7230 Section 3.2.2
        headers =
          case Map.get(headers, key) do
            nil -> Map.put(headers, key, value)
            existing -> Map.put(headers, key, existing <> ", " <> value)
          end

        parse_headers_and_body(rest, headers, false)

      _ ->
        # Invalid header, skip it
        parse_headers_and_body(rest, headers, false)
    end
  end

  defp parse_http_version("HTTP/1.1"), do: {1, 1}
  defp parse_http_version("HTTP/1.0"), do: {1, 0}
  defp parse_http_version("HTTP/2"), do: {2, 0}
  defp parse_http_version(_), do: {1, 1}

  defp read_ssl_headers(ssl_socket) do
    read_ssl_headers_acc(ssl_socket, %{})
  end

  defp read_ssl_headers_acc(ssl_socket, headers) do
    headers_timeout = get_inbound_timeout(:headers_timeout_ms, 10_000)

    case :ssl.recv(ssl_socket, 0, headers_timeout) do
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

  defp read_ssl_body(ssl_socket, headers, tenant_id, request_host) do
    # Check if client expects 100-continue
    expects_continue =
      Enum.any?(headers, fn {key, value} ->
        String.downcase(key) == "expect" && String.downcase(value) == "100-continue"
      end)

    # Send 100 Continue if client expects it
    if expects_continue do
      case :ssl.send(ssl_socket, "HTTP/1.1 100 Continue\r\n\r\n") do
        :ok ->
          Logger.debug("Sent 100 Continue to client (SSL)")

        {:error, reason} ->
          Logger.error("Failed to send 100 Continue (SSL): #{inspect(reason)}")
          throw({:continue_send_failed, reason})
      end
    end

    # Check for chunked transfer encoding
    transfer_encoding =
      Enum.find_value(headers, fn {key, value} ->
        if String.downcase(key) == "transfer-encoding" do
          String.downcase(value)
        end
      end)

    content_length = get_content_length(headers)

    # If Transfer-Encoding: chunked is present, use streaming with body capture
    if transfer_encoding == "chunked" do
      Logger.info("Client using chunked transfer encoding (SSL), enabling streaming with capture")

      start_streaming_with_collector(ssl_socket, :chunked, headers, tenant_id, request_host)
    else
      # Regular content-length based reading
      if is_integer(content_length) and content_length > 0 do
        if content_length >= streaming_threshold() do
          # Stream large bodies (>= streaming threshold) with body capture
          Logger.info(
            "Large SSL request body detected (#{content_length} bytes), using streaming with capture"
          )

          start_streaming_with_collector(
            ssl_socket,
            content_length,
            headers,
            tenant_id,
            request_host
          )
        else
          # Buffer small bodies (< streaming threshold) in memory
          :ssl.setopts(ssl_socket, [{:packet, :raw}])
          body_timeout = get_inbound_timeout(:body_timeout_ms, 60_000)
          :ssl.recv(ssl_socket, content_length, body_timeout)
        end
      else
        {:ok, ""}
      end
    end
  end

  defp send_ssl_response_to_client(ssl_socket, %Response{} = response) do
    # Handle nil status (connection closed without response)
    if response.status == nil do
      Logger.error("Received response with nil status from upstream, returning 502 Bad Gateway")

      error_response =
        "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: 84\r\nConnection: close\r\n\r\nBad Gateway\n\nThe upstream server closed the connection without sending a response.\n"

      :ssl.send(ssl_socket, error_response)
      :ssl.close(ssl_socket)
      {:error, :no_status_from_upstream}
    else
      # Send status line
      status_line = "HTTP/1.1 #{response.status} #{get_status_text(response.status)}\r\n"
      :ssl.send(ssl_socket, status_line)

      # Prepare body - handles both inline binary and streaming file indicator
      {body_binary, stream_file_path} =
        case response.body do
          nil ->
            {"", nil}

          "" ->
            {"", nil}

          {:stream_file, file_path, _size} ->
            # File-backed body - will use chunked transfer encoding
            {"", file_path}

          binary when is_binary(binary) ->
            {binary, nil}

          other ->
            {Jason.encode!(other), nil}
        end

      # Filter headers - remove hop-by-hop headers and headers we'll set ourselves
      filtered_headers =
        response.headers
        |> Enum.reject(fn {key, _values} ->
          String.downcase(key) in [
            "transfer-encoding",
            "content-length",
            "connection",
            "keep-alive",
            "proxy-authenticate",
            "proxy-authorization",
            "trailer",
            "upgrade",
            "proxy-connection"
          ]
        end)

      # Send filtered headers
      Enum.each(filtered_headers, fn {key, values} when is_list(values) ->
        Enum.each(values, fn value ->
          header_line = "#{key}: #{value}\r\n"
          :ssl.send(ssl_socket, header_line)
        end)
      end)

      # Status 101 means protocol switch - connection cannot be reused for HTTP
      connection_header =
        if response.status == 101, do: "Connection: close\r\n", else: "Connection: keep-alive\r\n"

      # For streamed files, use chunked transfer encoding
      # For inline bodies, use Content-Length
      if stream_file_path do
        :ssl.send(ssl_socket, "Transfer-Encoding: chunked\r\n")
        :ssl.send(ssl_socket, connection_header)
        :ssl.send(ssl_socket, "\r\n")
        stream_file_chunked(ssl_socket, stream_file_path, &:ssl.send/2)
      else
        content_length = byte_size(body_binary)
        :ssl.send(ssl_socket, "Content-Length: #{content_length}\r\n")
        :ssl.send(ssl_socket, connection_header)
        :ssl.send(ssl_socket, "\r\n")

        if content_length > 0 do
          :ssl.send(ssl_socket, body_binary)
        end
      end

      # Reset socket to HTTP packet mode for next request
      :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])
    end
  end

  # Legacy function for backward compatibility
  defp send_ssl_error_response(ssl_socket, status_code, status_text) do
    send_ssl_error_response(ssl_socket, status_code, status_text, %{})
  end

  # New function with headers support
  defp send_ssl_error_response(ssl_socket, status_code, status_text, headers) do
    send_ssl_error_response(ssl_socket, status_code, status_text, headers, nil)
  end

  # Full function with error details
  defp send_ssl_error_response(ssl_socket, status_code, status_text, headers, error_reason) do
    # Send detailed error body for client and server errors that we handle
    detailed_error_codes = [400, 413, 414, 431, 408, 502, 504, 507]

    if error_reason && status_code in detailed_error_codes do
      # Format error body based on Accept header
      {content_type, format} = determine_error_content_type(headers)
      body = format_error_body(status_code, status_text, error_reason, format)
      body_size = byte_size(body)

      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Type: #{content_type}; charset=utf-8\r\n" <>
          "Content-Length: #{body_size}\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n" <>
          body

      :ssl.send(ssl_socket, response)
    else
      # No error details or unsupported code, send empty response
      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Length: 0\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n"

      :ssl.send(ssl_socket, response)
    end
  end

  defp get_status_text(101), do: "Switching Protocols"
  defp get_status_text(200), do: "OK"
  defp get_status_text(201), do: "Created"
  defp get_status_text(202), do: "Accepted"
  defp get_status_text(204), do: "No Content"
  defp get_status_text(301), do: "Moved Permanently"
  defp get_status_text(302), do: "Found"
  defp get_status_text(303), do: "See Other"
  defp get_status_text(304), do: "Not Modified"
  defp get_status_text(307), do: "Temporary Redirect"
  defp get_status_text(308), do: "Permanent Redirect"
  defp get_status_text(400), do: "Bad Request"
  defp get_status_text(401), do: "Unauthorized"
  defp get_status_text(403), do: "Forbidden"
  defp get_status_text(404), do: "Not Found"
  defp get_status_text(408), do: "Request Timeout"
  defp get_status_text(413), do: "Payload Too Large"
  defp get_status_text(414), do: "URI Too Long"
  defp get_status_text(429), do: "Too Many Requests"
  defp get_status_text(431), do: "Request Header Fields Too Large"
  defp get_status_text(500), do: "Internal Server Error"
  defp get_status_text(502), do: "Bad Gateway"
  defp get_status_text(503), do: "Service Unavailable"
  defp get_status_text(504), do: "Gateway Timeout"
  defp get_status_text(507), do: "Insufficient Storage"
  defp get_status_text(_), do: "Unknown"

  # Helper functions for body storage conversion

  # Helper functions for ignored hosts

  # When tenant_id is nil, don't ignore (can't check settings without tenant)
  def should_ignore_host?(_host, nil), do: false

  def should_ignore_host?(host, tenant_id) when is_binary(host) do
    # Strip any port that might be in the host string
    clean_host =
      case String.split(host, ":", parts: 2) do
        [hostname, _port] -> hostname
        [hostname] -> hostname
      end

    # Get recording mode and host lists from cache for the specific tenant (no database query!)
    recording_mode = Settings.get_recording_mode(tenant_id)

    result =
      case recording_mode do
        :record_selected ->
          # In record_selected mode: ignore (passthrough) everything EXCEPT recorded_hosts
          recorded_hosts = Settings.get_recorded_hosts(tenant_id)

          Logger.debug(
            "Checking if #{clean_host} should be recorded for tenant #{inspect(tenant_id)} (record_selected mode). Recorded hosts: #{inspect(recorded_hosts)}"
          )

          # Return true (ignore/passthrough) if host is NOT in recorded_hosts
          not Enum.any?(recorded_hosts, fn pattern ->
            match_host_pattern?(clean_host, pattern)
          end)

        _ ->
          # Default :record_all mode: record everything EXCEPT ignored_hosts (current behavior)
          ignored_hosts = Settings.get_ignored_hosts(tenant_id)

          Logger.debug(
            "Checking if #{clean_host} should be ignored for tenant #{inspect(tenant_id)} (record_all mode). Ignored hosts: #{inspect(ignored_hosts)}"
          )

          # Return true (ignore/passthrough) if host is in ignored_hosts
          Enum.any?(ignored_hosts, fn pattern ->
            match_host_pattern?(clean_host, pattern)
          end)
      end

    Logger.debug("Host #{clean_host} should be ignored (passthrough): #{result}")
    result
  end

  def should_ignore_host?(_, _), do: false

  # Determine if SSL termination should be used based on port number
  # Removed should_use_ssl_termination? - now using protocol detection instead

  defp match_host_pattern?(host, pattern) do
    cond do
      # Exact match
      host == pattern ->
        true

      # Wildcard subdomain match (e.g., *.example.com)
      String.starts_with?(pattern, "*.") ->
        domain = String.slice(pattern, 2..-1//1)
        String.ends_with?(host, domain)

      # Check if pattern is a base domain that should match subdomains
      # e.g., "google.com" should match "www.google.com", "mail.google.com", etc.
      !String.contains?(pattern, "*") ->
        host == pattern || String.ends_with?(host, "." <> pattern)

      # No match
      true ->
        false
    end
  end

  defp get_header_value(headers, header_name) do
    header_name_lower = String.downcase(header_name)

    case Enum.find(headers, fn {key, _value} ->
           String.downcase(key) == header_name_lower
         end) do
      {_key, values} when is_list(values) -> List.first(values)
      {_key, value} -> value
      nil -> nil
    end
  end

  defp format_error_reason(%HTTPError{reason: {:invalid_request_target, uri}}) do
    """
    Malformed URI - The request URI contains invalid or unencoded characters.

    URI: #{uri}

    Common issues:
    - Special characters like ^, [, ], {, }, |, \, `, and spaces must be URL-encoded
    - Use %5E for ^, %20 for space, etc.
    - Ensure query parameters are properly encoded
    """
  end

  defp format_error_reason(%HTTPError{reason: {:request_uri_too_long, details}}) do
    """
    URI Too Long - The request URI exceeds the maximum allowed length.

    Maximum URI length: 8192 characters

    Consider:
    - Moving parameters to the request body (use POST instead of GET)
    - Shortening or removing unnecessary query parameters
    - Breaking the request into multiple smaller requests

    Details: #{inspect(details)}
    """
  end

  defp format_error_reason(%HTTPError{reason: {:header_too_large, details}}) do
    """
    Request Header Fields Too Large - The request headers exceed the maximum allowed size.

    Maximum header size: 8KB per header, 32KB total

    Common causes:
    - Too many cookies being sent
    - Extremely long authorization tokens
    - Custom headers with excessive data

    Consider:
    - Reducing the number of headers
    - Shortening header values
    - Moving data to the request body

    Details: #{inspect(details)}
    """
  end

  defp format_error_reason(%HTTPError{reason: {:invalid_header, details}}) do
    """
    Invalid Header Format - The request contains malformed header fields.

    Common issues:
    - Header names containing invalid characters
    - Missing colon separator
    - Control characters in header values

    Details: #{inspect(details)}
    """
  end

  defp format_error_reason(%HTTPError{reason: reason}),
    do: "HTTP protocol error - #{inspect(reason)}"

  defp format_error_reason(%ReactiveProxy.Proxy.TransportError{reason: :nxdomain}),
    do: "DNS resolution failed - Could not resolve the upstream server hostname"

  defp format_error_reason(%ReactiveProxy.Proxy.TransportError{reason: :econnrefused}),
    do: "Connection refused - The upstream server is not accepting connections"

  defp format_error_reason(%ReactiveProxy.Proxy.TransportError{reason: :timeout}) do
    timeout_ms = get_outbound_timeout(:read_timeout_ms, 600_000)
    timeout_seconds = div(timeout_ms, 1000)

    """
    Gateway Timeout - The upstream server did not respond within the timeout period.

    Timeout: #{timeout_seconds} seconds (#{div(timeout_seconds, 60)} minutes)

    Possible causes:
    - Upstream server is overloaded or unresponsive
    - Network issues between proxy and upstream server
    - Long-running operation on upstream server
    - Deadlock or infinite loop in upstream application

    Consider:
    - Retrying the request
    - Checking upstream server health
    - Breaking down long operations into smaller chunks
    """
  end

  defp format_error_reason(%ReactiveProxy.Proxy.TransportError{reason: :ehostunreach}),
    do: "Host unreachable - Cannot reach the upstream server"

  defp format_error_reason(%ReactiveProxy.Proxy.TransportError{reason: :enotconn}),
    do: "Not connected - The connection to the upstream server was lost"

  defp format_error_reason(%ReactiveProxy.Proxy.TransportError{reason: :closed}),
    do: "Connection closed - The upstream server closed the connection unexpectedly"

  defp format_error_reason(%ReactiveProxy.Proxy.TransportError{reason: reason}),
    do: format_error_reason(reason)

  defp format_error_reason(%RuntimeError{message: message}) when is_binary(message) do
    cond do
      String.contains?(message, "Finch was unable to provide a connection") ->
        "Connection pool exhausted - Too many concurrent requests"

      String.contains?(message, "timeout") ->
        "Request timeout - The upstream server took too long to respond"

      true ->
        "Server error - #{String.slice(message, 0, 100)}"
    end
  end

  defp format_error_reason({:error, :body_too_large}) do
    """
    Payload Too Large - The request body exceeds the maximum allowed size.

    Maximum body size: 100MB

    Consider:
    - Compressing the request data
    - Splitting into multiple smaller requests
    - Using chunked transfer encoding
    - Uploading large files separately
    """
  end

  defp format_error_reason({:error, :storage_failed}) do
    """
    Insufficient Storage - The proxy server cannot store the request/response data.

    This may be due to:
    - Disk space limitations
    - File system permissions
    - Storage quota exceeded

    Please contact the proxy administrator if this persists.
    """
  end

  defp format_error_reason(:econnrefused),
    do: "Connection refused - The upstream server is not accepting connections"

  defp format_error_reason(:timeout),
    do: "Request timeout - The upstream server took too long to respond"

  defp format_error_reason(:nxdomain),
    do: "DNS resolution failed - Could not resolve the upstream server hostname"

  defp format_error_reason(:ehostunreach),
    do: "Host unreachable - Cannot reach the upstream server"

  defp format_error_reason(:closed),
    do: "Connection closed - The upstream server closed the connection unexpectedly"

  defp format_error_reason(:enotconn),
    do: "Not connected - The connection to the upstream server was lost"

  defp format_error_reason({:timeout, _}),
    do: "Request timeout - The upstream server took too long to respond"

  # Handle connection_failed with detailed error from Mint
  defp format_error_reason({:connection_failed, %Mint.TransportError{reason: reason}}) do
    format_connection_failed_reason(reason)
  end

  defp format_error_reason({:connection_failed, reason}) do
    """
    Connection Failed - Could not establish connection to the upstream server.

    #{format_connection_failed_reason(reason)}
    """
  end

  defp format_error_reason(:connection_failed) do
    """
    Connection Failed - Could not establish connection to the upstream server.

    This may be due to:
    - SSL/TLS certificate verification failure
    - Network connectivity issues
    - Firewall blocking the connection
    - Invalid proxy configuration

    Check the proxy logs for more details.
    """
  end

  defp format_error_reason(reason) when is_atom(reason), do: "Network error - #{reason}"
  defp format_error_reason(reason) when is_binary(reason), do: "Error - #{reason}"

  defp format_error_reason(_reason),
    do: "An unexpected error occurred while connecting to the upstream server"

  defp format_connection_failed_reason({:tls_alert, {:bad_certificate, message}})
       when is_list(message) do
    msg_str = List.to_string(message)

    cond do
      String.contains?(msg_str, "selfsigned_peer") ->
        """
        SSL Certificate Error - Self-signed certificate rejected

        The server presented a self-signed certificate that could not be verified.

        To resolve this:
        1. Add the server's CA certificate to your tenant's trusted certificates
        2. Or configure the tenant to skip verification for this hostname
        3. Or use a certificate signed by a trusted Certificate Authority

        Server certificate details are logged in the proxy error log.
        """

      String.contains?(msg_str, "unknown_ca") ->
        """
        SSL Certificate Error - Unknown Certificate Authority

        The server's certificate was signed by an unknown or untrusted CA.

        To resolve this:
        1. Add the signing CA certificate to your tenant's trusted certificates
        2. Or configure the tenant to skip verification for this hostname
        3. Verify the server is using the correct certificate

        Server certificate details are logged in the proxy error log.
        """

      true ->
        """
        SSL Certificate Error - #{msg_str}

        The server's SSL/TLS certificate could not be verified.

        To resolve this:
        1. Check the certificate is valid and not expired
        2. Add required CA certificates to your tenant's trusted certificates
        3. Or configure the tenant to skip verification for this hostname

        Server certificate details are logged in the proxy error log.
        """
    end
  end

  defp format_connection_failed_reason({:tls_alert, alert}) do
    """
    SSL/TLS Handshake Failed - #{inspect(alert)}

    The SSL/TLS connection could not be established due to a handshake error.

    Common causes:
    - Protocol version mismatch
    - Cipher suite incompatibility
    - Certificate verification failure
    - Invalid server configuration

    Check the proxy logs for more details.
    """
  end

  defp format_connection_failed_reason(reason) do
    "Underlying error: #{inspect(reason)}"
  end

  defp determine_error_content_type(headers) when is_map(headers) do
    accept_header = Map.get(headers, "Accept") || Map.get(headers, "accept") || "text/plain"
    determine_error_content_type_from_string(accept_header)
  end

  defp determine_error_content_type(headers) when is_list(headers) do
    accept_header = get_header_value(headers, "Accept") || "text/plain"
    determine_error_content_type_from_string(accept_header)
  end

  defp determine_error_content_type(_), do: {"text/plain", :text}

  defp determine_error_content_type_from_string(accept_header) do
    cond do
      String.contains?(accept_header, "application/json") -> {"application/json", :json}
      String.contains?(accept_header, "application/xml") -> {"application/xml", :xml}
      String.contains?(accept_header, "text/xml") -> {"text/xml", :xml}
      String.contains?(accept_header, "text/plain") -> {"text/plain", :text}
      true -> {"text/plain", :text}
    end
  end

  defp format_error_body(status_code, status_text, error_reason, format) do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
    formatted_reason = format_error_reason(error_reason)

    # Build canonical JSON structure first
    base_error = %{
      error: status_text,
      message: "The proxy server encountered an error while processing your request",
      status: status_code,
      timestamp: timestamp
    }

    # Add structured details for specific error types
    error_data =
      case error_reason do
        %HTTPError{reason: {:invalid_request_target, uri}} ->
          Map.merge(base_error, %{
            reason: "Malformed URI - The request URI contains invalid or unencoded characters",
            details: %{
              uri: uri,
              hint: "Special characters must be URL-encoded (e.g., ^ as %5E, space as %20)"
            }
          })

        %HTTPError{reason: {:request_uri_too_long, _}} ->
          Map.merge(base_error, %{
            reason: "URI Too Long",
            details: %{
              max_length: 8192,
              hint: "Move parameters to request body or shorten the URI"
            }
          })

        %HTTPError{reason: {:header_too_large, _}} ->
          Map.merge(base_error, %{
            reason: "Request Header Fields Too Large",
            details: %{
              max_header_size: "8KB per header, 32KB total",
              hint: "Reduce header size or number of headers"
            }
          })

        {:error, :body_too_large} ->
          Map.merge(base_error, %{
            reason: "Payload Too Large",
            details: %{
              max_size: "100MB",
              hint: "Compress or split the request into smaller chunks"
            }
          })

        %ReactiveProxy.Proxy.TransportError{reason: :timeout} ->
          Map.merge(base_error, %{
            reason: "Gateway Timeout",
            details: %{
              timeout: "600 seconds",
              hint: "The upstream server took too long to respond"
            }
          })

        _ ->
          Map.put(base_error, :reason, formatted_reason)
      end

    # Transform canonical structure to requested format
    case format do
      :json ->
        Jason.encode!(error_data)

      :xml ->
        error_to_xml(error_data)

      _ ->
        error_to_text(error_data)
    end
  end

  defp error_to_xml(error_data) do
    details_xml =
      case Map.get(error_data, :details) do
        nil ->
          ""

        details ->
          details_items =
            Enum.map(details, fn {k, v} ->
              "    <#{k}>#{escape_xml(to_string(v))}</#{k}>"
            end)

          if Enum.any?(details_items) do
            "\n  <details>\n#{Enum.join(details_items, "\n")}\n  </details>"
          else
            ""
          end
      end

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <error>
      <title>#{escape_xml(error_data.error)}</title>
      <message>#{escape_xml(error_data.message)}</message>
      <status>#{error_data.status}</status>
      <reason>#{escape_xml(error_data.reason)}</reason>
      <timestamp>#{error_data.timestamp}</timestamp>#{details_xml}
    </error>
    """
  end

  defp error_to_text(error_data) do
    # Build text representation with optional details
    details_text =
      case Map.get(error_data, :details) do
        nil ->
          ""

        details when details == %{} ->
          ""

        details ->
          hint = Map.get(details, :hint)

          if hint do
            "\nHint: #{hint}"
          else
            ""
          end
      end

    """
    #{error_data.error}

    #{error_data.message}

    #{error_data.reason}#{details_text}
    Time: #{error_data.timestamp}
    """
  end

  defp escape_xml(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  def should_record_exchange(_request_data, tenant_id) do
    # First check what evaluation mode we're in
    case RuleEvaluator.get_evaluation_mode(tenant_id) do
      {:compiled, _module_name, version} ->
        # We're using compiled rules, check the compiler options
        case get_compiler_options_for_version(tenant_id, version) do
          {:ok, options} ->
            # Record exchanges by default in compiled mode, unless explicitly disabled
            result =
              case Map.fetch(options, "record_exchanges") do
                {:ok, val} -> !!val
                :error -> !!Map.get(options, :record_exchanges, true)
              end

            Logger.debug(
              "[should_record_exchange] compiled mode: tenant=#{tenant_id} version=#{version} options=#{inspect(options)} result=#{result}"
            )

            result

          error ->
            Logger.warning(
              "[should_record_exchange] failed to get options: tenant=#{tenant_id} version=#{version} error=#{inspect(error)}"
            )

            # Default to recording if we can't get options
            true
        end

      :interpreted ->
        # For interpreted mode, always record
        true
    end
  end

  def should_record_based_on_rate_limit(nil), do: true

  def should_record_based_on_rate_limit(tenant_id) do
    # Check rate limit - returns true if recording is allowed, false if rate limited
    case RateLimitChecker.check_http_limit(tenant_id) do
      {:ok, :record} -> true
      {:error, :rate_limited, _reason} -> false
    end
  end

  defp get_compiler_options_for_version(tenant_id, version) do
    alias ReactiveProxy.RoutingRules.Storage

    case Storage.get_module(tenant_id, version) do
      {:ok, module_data} when is_map(module_data.metadata) ->
        Logger.debug(
          "[get_compiler_options] metadata=#{inspect(module_data.metadata)} metadata_keys=#{inspect(Map.keys(module_data.metadata))}"
        )

        # Handle both string and atom keys
        options =
          Map.get(module_data.metadata, "compiler_options") ||
            Map.get(module_data.metadata, :compiler_options, %{})

        Logger.debug("[get_compiler_options] resolved options=#{inspect(options)}")

        {:ok, options}

      {:ok, module_data} ->
        Logger.warning(
          "[get_compiler_options] metadata not a map: #{inspect(module_data.metadata)}"
        )

        {:error, :invalid_metadata}

      error ->
        Logger.warning("[get_compiler_options] Storage.get_module error: #{inspect(error)}")
        {:error, :not_found}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp record_client_handshake_error(
         tenant_id,
         host,
         port,
         error_reason,
         cert_file,
         socket,
         client_ip
       ) do
    {error_type, error_message} = CertificateError.classify_ssl_error(error_reason)

    # Record inbound connection so the cert error can link to it
    inbound_id =
      record_handshake_error_inbound_connection(socket, host, port, client_ip, tenant_id)

    # Read the certificate PEM if available
    certificate_pem =
      case cert_file do
        nil ->
          nil

        path when is_binary(path) ->
          case File.read(path) do
            {:ok, pem} -> pem
            {:error, _} -> nil
          end

        _ ->
          nil
      end

    attrs = %{
      tenant_id: tenant_id,
      host: host,
      port: port,
      error_direction: :client_handshake,
      error_type: error_type,
      error_message: error_message,
      server_certificate_pem: certificate_pem,
      inbound_connection_id: inbound_id,
      occurred_at: DateTime.utc_now()
    }

    case CertificateErrorRecorder.create(attrs) do
      {:ok, error_id} ->
        Logger.info(
          "[SSL Error] Recorded client handshake error for #{host}:#{port} - #{error_type}"
        )

        # Broadcast to LiveView subscribers via StreamBuffer
        error_map = CertificateErrorRecorder.build_error_map(attrs, error_id)
        tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(tenant_id)
        stream_type = ReactiveProxy.StreamTypes.certificate_errors(tenant_id_str)

        ReactiveProxy.StreamBuffer.add_message(
          stream_type,
          {:certificate_error_created, error_map},
          %{tenant_id: tenant_id_str}
        )

      {:error, error} ->
        Logger.error("[SSL Error] Failed to record client handshake error: #{inspect(error)}")
    end

    inbound_id
  end

  # Record an inbound connection for a failed client handshake.
  # Returns the inbound_connection_id for the caller to pass to close_connection/3.
  defp record_handshake_error_inbound_connection(socket, host, port, client_ip, tenant_id) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = get_socket_peername_port(socket)

    ConnectionRecorder.record_inbound_open(%{
      connection_id: connection_id,
      connection_type: :https,
      client_ip: client_ip,
      client_port: client_port,
      target_host: host,
      target_port: port,
      tenant_id: tenant_id
    })
  end
end
