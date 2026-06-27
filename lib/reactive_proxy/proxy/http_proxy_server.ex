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
  alias ReactiveProxy.Proxy.HttpMethod
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxy.Proxy.StreamingHttpAdapter
  alias ReactiveProxy.Proxy.ProtocolDetector
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.SsrfProtection
  alias ReactiveProxy.Proxy.TlsHandshakeParser
  alias ReactiveProxy.Proxy.TlsInfoExtractor
  alias ReactiveProxy.Proxy.TrustedForwardedProto
  alias ReactiveProxy.Proxy.WebSocketHandler
  alias ReactiveProxy.Proxy.WebSocketRecorder
  alias ReactiveProxy.RateLimiting.RateLimitChecker
  alias ReactiveProxy.RoutingRules.RuleEvaluator
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.Testing.AutoMockCreator
  alias ReactiveProxy.Testing.Test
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
    # IP-authenticated HTTP/1.1 traffic is dispatched to PathSelector, which
    # routes the request either through the streaming substrate or to the
    # parse-reserialize fall-back (h2c_upgrade / protocol_mismatch). Tenants
    # that authenticate per-request via Proxy-Authorization headers fall
    # through to the parse-reserialize path (no tenant context yet).
    case maybe_dispatch_streaming(socket, initial_data, real_client_ip) do
      :handled ->
        :ok

      :continue ->
        do_handle_http1_connection_parse(socket, initial_data, connection_id, real_client_ip)

      {:fallback, raw_bytes, inbound_connection_id} ->
        # FR-014: the streaming path detected a rule transformation and
        # handed the connection back. Re-feed the raw request bytes to the
        # parse-reserialize handler, carrying along the inbound connection
        # id the streaming dispatch already recorded so
        # `maybe_record_plain_http_connection/3` doesn't record a duplicate
        # row for the same TCP connection.
        do_handle_http1_connection_parse(
          socket,
          raw_bytes,
          connection_id,
          real_client_ip,
          inbound_connection_id
        )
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

  # Resolve tenant_id for byte-faithful dispatch. IP-only first; if that
  # yields nothing, parse the request head from `initial_data` and retry
  # with headers (covers Proxy-Authorization tenants). Any partial-head
  # case falls through to parse-reserialize.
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
  # complete in `initial_data`, or `:incomplete` when more bytes are needed.
  # Header keys are downcased so callers can do `Map.get(headers, "proxy-authorization")`
  # regardless of how the client cased the original header.
  def peek_request_headers(initial_data) do
    parser = ReactiveProxy.Proxy.Streaming.Http1RequestParser.new()

    case ReactiveProxy.Proxy.Streaming.Http1RequestParser.feed(parser, initial_data) do
      {:complete, %{headers: headers}, _rest} ->
        {:ok, Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)}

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
      :unauthenticated ->
        # Full request head present and no tenant resolves — definitively
        # unauthenticated. Reject at the streaming front door with 407
        # (mirroring the legacy `process_request_with_auth` behaviour:
        # rate-limit the source + `build_auth_required_response/0`) instead of
        # dropping the connection to the legacy parse-reserialize handler.
        # (Stage 1, Route 2b — see docs/LEGACY_CODE_REMOVAL_PLAN.md.)
        AuthRateLimiter.record_failure(real_client_ip)
        send_to_socket(socket, Authenticator.build_auth_required_response())
        close_socket(socket)
        :handled

      :incomplete ->
        # Request head not fully present, so a Proxy-Authorization tenant can't
        # be resolved yet. Fall through to the legacy parse-reserialize handler,
        # which reads the full head from the socket. (Route 2a — completing the
        # head inline on the streaming path — is the follow-up that closes this.)
        _ = ReactiveProxy.Proxy.Streaming.PathSelector.select_streaming(:http1, nil, [])
        emit_legacy_dispatch(:auth_undetermined_incomplete, nil, :tcp)
        :continue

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

  # Stage-0 (legacy-removal) instrumentation: count connections that bypass the
  # streaming forwarder and drop to the legacy parse-reserialize handler, split
  # by reason. Confirms the fallback routes trend to ~0 before the legacy
  # forwarding path is deleted (see docs/LEGACY_CODE_REMOVAL_PLAN.md, Stage 1).
  # Emitted only on the cold fallback path — never on the streaming hot path.
  # NOTE: the test-id `{:fallback}` route (Route 1) is already covered by the
  # Forwarder's `[:reactive_proxy, :streaming, :connection, :stop]` reason=:fallback;
  # this event covers the `:continue` routes that bypass the Forwarder entirely.
  defp emit_legacy_dispatch(reason, tenant_id, transport) do
    :telemetry.execute(
      [:reactive_proxy, :streaming, :legacy_dispatch],
      %{count: 1},
      %{reason: reason, tenant_id: tenant_id, transport: transport}
    )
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

        result =
          ReactiveProxy.Proxy.Streaming.Forwarder.handle_connection(
            socket,
            ctx,
            initial_data: initial_data
          )

        case result do
          {:fallback, raw_bytes} ->
            # Don't close the inbound — the parse-reserialize handler takes
            # over ownership. Attach the inbound_connection_id recorded above
            # so the parse handler reuses it instead of recording a duplicate
            # inbound row for the same TCP connection.
            {:fallback, raw_bytes, inbound_connection_id}

          _ ->
            close_socket(socket)
            :handled
        end

      :legacy ->
        emit_legacy_dispatch(:path_selector_legacy, tenant_id, :tcp)
        :continue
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

  # Read body that was deferred until after authentication
  # This allows us to have tenant context for file storage decisions
  defp read_deferred_body(socket, request_data, tenant_id) do
    case request_data.body do
      {:deferred, body_buffer} ->
        # Extract request_host from URI for domain-based file storage filtering
        request_host = extract_host_from_url(build_url(request_data))

        case read_body_with_buffer(
               socket,
               request_data.headers,
               request_data.method,
               tenant_id,
               request_host,
               body_buffer
             ) do
          {:ok, body} ->
            {:ok, Map.put(request_data, :body, body)}

          {:error, reason} ->
            {:error, reason}
        end

      # Body was already read (e.g., for CONNECT requests or small bodies)
      body when is_binary(body) ->
        {:ok, request_data}

      # Streaming body - already set up
      {:stream, _, _, _, _, _, _, _} = streaming_tuple ->
        {:ok, Map.put(request_data, :body, streaming_tuple)}

      other ->
        Logger.warning("Unexpected body format in read_deferred_body: #{inspect(other)}")
        {:ok, request_data}
    end
  end

  # Read body with pre-read buffer data (from initial protocol detection read)
  defp read_body_with_buffer(socket, headers, method, tenant_id, request_host, body_buffer) do
    handle_100_continue(socket, headers)

    transfer_encoding = get_transfer_encoding(headers)
    content_length = get_content_length(headers)

    read_body_content_with_buffer(
      socket,
      headers,
      method,
      tenant_id,
      request_host,
      body_buffer,
      %{
        transfer_encoding: transfer_encoding,
        content_length: content_length
      }
    )
  end

  defp handle_100_continue(socket, headers) do
    expects_continue =
      Enum.any?(headers, fn {key, value} ->
        String.downcase(key) == "expect" && String.downcase(value) == "100-continue"
      end)

    if expects_continue do
      case send_to_socket(socket, "HTTP/1.1 100 Continue\r\n\r\n") do
        :ok ->
          Logger.debug("Sent 100 Continue to client")

        {:error, reason} ->
          Logger.error("Failed to send 100 Continue: #{inspect(reason)}")
          throw({:continue_send_failed, reason})
      end
    end
  end

  defp get_transfer_encoding(headers) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == "transfer-encoding" do
        String.downcase(value)
      end
    end)
  end

  @no_body_methods ["GET", "HEAD", "DELETE", "OPTIONS"]

  # Read body content with pre-read buffer support
  defp read_body_content_with_buffer(
         socket,
         headers,
         method,
         tenant_id,
         request_host,
         buffer,
         opts
       ) do
    method_upper = String.upcase(to_string(method))

    cond do
      # No-body methods - ignore buffer and return empty
      method_upper in @no_body_methods ->
        {:ok, ""}

      # Chunked encoding - delegate to streaming with any pre-read buffer data
      opts[:transfer_encoding] == "chunked" ->
        Logger.debug("Client using chunked transfer encoding, enabling streaming with capture")
        start_streaming_with_collector(socket, :chunked, headers, tenant_id, request_host, buffer)

      # Has content-length
      is_integer(opts[:content_length]) and opts[:content_length] > 0 ->
        read_body_with_content_length(
          socket,
          headers,
          tenant_id,
          request_host,
          buffer,
          opts[:content_length]
        )

      # No body
      true ->
        {:ok, ""}
    end
  end

  defp read_body_with_content_length(
         socket,
         headers,
         tenant_id,
         request_host,
         buffer,
         content_length
       ) do
    buffer_size = byte_size(buffer)

    cond do
      # Buffer already contains the full body
      buffer_size >= content_length ->
        {:ok, binary_part(buffer, 0, content_length)}

      # Large body - use streaming (buffer will be handled by streaming)
      content_length >= streaming_threshold() ->
        Logger.debug(
          "Large request body detected (#{content_length} bytes), using streaming with capture"
        )

        start_streaming_with_collector(
          socket,
          content_length,
          headers,
          tenant_id,
          request_host,
          buffer
        )

      # Small body, partial in buffer - read the rest from socket
      buffer_size > 0 ->
        remaining = content_length - buffer_size
        :inet.setopts(socket, [{:packet, :raw}])
        body_timeout = get_inbound_timeout(:body_timeout_ms, 60_000)

        case :gen_tcp.recv(socket, remaining, body_timeout) do
          {:ok, rest} -> {:ok, buffer <> rest}
          error -> error
        end

      # Buffer is empty - read full body from socket
      true ->
        :inet.setopts(socket, [{:packet, :raw}])
        body_timeout = get_inbound_timeout(:body_timeout_ms, 60_000)
        :gen_tcp.recv(socket, content_length, body_timeout)
    end
  end

  # Start streaming with StreamingBodyCollector for body capture
  # The buffer parameter contains any bytes already read during protocol detection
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

  defp get_content_encoding(headers) do
    Enum.find_value(headers, nil, fn {key, value} ->
      if String.downcase(key) == "content-encoding" do
        String.downcase(to_string(value))
      end
    end)
  end

  # Fetch tenant's large payload domain configuration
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

  # Create a streaming function for reading body from socket with body capture
  # Returns a generator function that Mint can call repeatedly to get chunks
  # Format: {:stream, size, socket, collector, result_pid, read_timeout_ms, initial_bytes_read, buffer}
  # The buffer contains pre-read data that needs to be yielded first, then continue from socket
  defp create_body_stream_function(
         socket,
         size_or_chunked,
         collector,
         result_pid,
         read_timeout_ms,
         initial_bytes_read,
         buffer
       ) do
    # Tee streaming with body capture
    case size_or_chunked do
      :chunked ->
        if byte_size(buffer) > 0 do
          # Buffer contains pre-read chunked data — parse chunks from buffer first,
          # then fall back to socket when buffer is exhausted
          create_tee_chunked_stream_with_buffer(
            socket,
            collector,
            result_pid,
            read_timeout_ms,
            buffer
          )
        else
          create_tee_chunked_stream(socket, collector, result_pid, read_timeout_ms)
        end

      content_length when is_integer(content_length) ->
        # Use 16KB chunks to stay within the HTTP/2 default stream window size (65,535 bytes).
        # 64KB chunks (65,536 bytes) exceed the window by 1 byte, causing the first chunk
        # to always fail with {:exceeds_window_size, :stream, 65535} - zero data reaches
        # the upstream, so no WINDOW_UPDATE is ever sent, causing a permanent deadlock.
        chunk_size = 16_384

        # If we have buffered data, yield it first then continue from socket
        if byte_size(buffer) > 0 do
          # Create initial generator that yields buffer, then continues with socket reading
          create_tee_fixed_stream_with_buffer(
            socket,
            content_length,
            initial_bytes_read,
            chunk_size,
            collector,
            result_pid,
            read_timeout_ms,
            buffer
          )
        else
          create_tee_fixed_stream(
            socket,
            content_length,
            initial_bytes_read,
            chunk_size,
            collector,
            result_pid,
            read_timeout_ms
          )
        end
    end
  end

  # Create tee stream that first yields buffered data, then continues from socket.
  # Splits the buffer into chunk_size pieces to respect HTTP/2 flow control windows.
  defp create_tee_fixed_stream_with_buffer(
         socket,
         total_size,
         bytes_read,
         chunk_size,
         collector,
         result_pid,
         read_timeout_ms,
         buffer
       ) do
    fn ->
      buffer_size = byte_size(buffer)
      actual_chunk_size = min(buffer_size, chunk_size)
      <<chunk::binary-size(actual_chunk_size), rest::binary>> = buffer

      Logger.debug("[TEE] Yielding #{actual_chunk_size}/#{buffer_size} buffered bytes")

      next_fn =
        if byte_size(rest) > 0 do
          create_tee_fixed_stream_with_buffer(
            socket,
            total_size,
            bytes_read,
            chunk_size,
            collector,
            result_pid,
            read_timeout_ms,
            rest
          )
        else
          create_tee_fixed_stream(
            socket,
            total_size,
            bytes_read,
            chunk_size,
            collector,
            result_pid,
            read_timeout_ms
          )
        end

      {:ok, chunk, next_fn}
    end
  end

  # Parse chunked encoding from a pre-read buffer, yielding decoded chunks.
  # Falls back to socket reading when buffer is exhausted.
  defp create_tee_chunked_stream_with_buffer(
         socket,
         collector,
         result_pid,
         read_timeout_ms,
         buffer
       ) do
    fn ->
      case parse_next_chunk_from_buffer(buffer) do
        {:chunk, data, rest} ->
          # Tee to collector, threading updated state through
          updated_collector =
            case tee_to_collector(collector, data) do
              {:ok, updated} -> updated
              {:stop_collecting, _reason, updated} -> updated
            end

          next_fn =
            if byte_size(rest) > 0 do
              create_tee_chunked_stream_with_buffer(
                socket,
                updated_collector,
                result_pid,
                read_timeout_ms,
                rest
              )
            else
              create_tee_chunked_stream(socket, updated_collector, result_pid, read_timeout_ms)
            end

          {:ok, data, next_fn}

        :eof ->
          finalize_and_store(collector, result_pid)
          :eof

        :need_more_data ->
          create_tee_chunked_stream_from_partial(
            socket,
            collector,
            result_pid,
            read_timeout_ms,
            buffer
          ).()

        {:error, reason} ->
          Logger.error("Chunked encoding parse error: #{inspect(reason)}")
          cleanup_streaming_resources(collector, result_pid)
          {:error, reason}
      end
    end
  end

  # Parse one chunk from a chunked-encoding buffer.
  # Returns {:chunk, data, rest}, :eof, or :need_more_data
  defp parse_next_chunk_from_buffer(buffer) do
    # Chunk format: SIZE\r\nDATA\r\n
    # Use :binary.split instead of String.split — bodies can contain non-UTF-8 data
    case :binary.split(buffer, "\r\n") do
      [size_str, rest] ->
        # Strip chunk extensions (RFC 7230 §4.1.1: size ";" ext-name "=" ext-val)
        # and leading/trailing whitespace. Use binary ops only — String.trim/1
        # raises UnicodeConversionError on non-UTF-8 from malicious clients.
        size_str = size_str |> :binary.split(";") |> hd() |> trim_binary()

        case Integer.parse(size_str, 16) do
          {0, _} ->
            # Zero chunk terminates the body. Parse any trailer headers in `rest`.
            trailers = parse_trailers_from_buffer(rest)
            if trailers == [], do: :eof, else: {:eof, trailers}

          {size, _} when size > 0 ->
            if byte_size(rest) >= size + 2 do
              case rest do
                <<data::binary-size(size), "\r\n", remaining::binary>> ->
                  {:chunk, data, remaining}

                _ ->
                  :need_more_data
              end
            else
              :need_more_data
            end

          _ ->
            {:error, :invalid_chunk_size}
        end

      _ ->
        :need_more_data
    end
  end

  # Binary-safe whitespace trim (avoids String.trim UnicodeConversionError on non-UTF-8)
  defp trim_binary(bin) do
    bin
    |> :binary.replace(<<" ">>, <<>>, [:global])
    |> :binary.replace(<<"\t">>, <<>>, [:global])
  end

  # Parse trailer headers from the remaining buffer after the zero chunk.
  # Format: name: value\r\n ... \r\n
  defp parse_trailers_from_buffer(rest) do
    rest
    |> :binary.split("\r\n", [:global])
    |> Enum.take_while(fn line -> line != "" end)
    |> Enum.flat_map(fn line ->
      case :binary.split(line, ":") do
        [name, value] ->
          [{String.downcase(String.trim(name)), String.trim(value)}]

        _ ->
          []
      end
    end)
  end

  # Read trailer headers from the socket after the zero chunk terminator.
  # Returns a (possibly empty) list of {name, value} tuples.
  defp read_chunked_trailers(socket, is_ssl) do
    set_packet_mode(socket, :line, is_ssl)
    do_read_chunked_trailers(socket, is_ssl, [])
  end

  defp do_read_chunked_trailers(socket, is_ssl, acc) do
    case socket_recv(socket, 0, 1000, is_ssl) do
      {:ok, line} ->
        # String.trim strips whitespace AND \r\n (which :line mode includes)
        trimmed = String.trim(line)

        if trimmed == "" do
          Enum.reverse(acc)
        else
          case :binary.split(trimmed, ":") do
            [name, value] ->
              trailer = {String.downcase(String.trim(name)), String.trim(value)}
              do_read_chunked_trailers(socket, is_ssl, [trailer | acc])

            _ ->
              do_read_chunked_trailers(socket, is_ssl, acc)
          end
        end

      {:error, reason} ->
        Logger.warning("[HttpProxyServer] Failed to read chunked trailers: #{inspect(reason)}")
        Enum.reverse(acc)
    end
  end

  # Handle partial buffer: read more from socket and continue parsing
  defp create_tee_chunked_stream_from_partial(
         socket,
         collector,
         result_pid,
         read_timeout_ms,
         partial_buffer
       ) do
    fn ->
      is_ssl = ssl_socket?(socket)
      set_packet_mode(socket, :raw, is_ssl)

      case socket_recv(socket, 0, read_timeout_ms, is_ssl) do
        {:ok, more_data} ->
          combined = partial_buffer <> more_data

          create_tee_chunked_stream_with_buffer(
            socket,
            collector,
            result_pid,
            read_timeout_ms,
            combined
          ).()

        {:error, reason} ->
          cleanup_streaming_resources(collector, result_pid)
          {:error, reason}
      end
    end
  end

  # Create streaming function for chunked transfer encoding
  defp create_chunked_stream_function(socket, read_timeout_ms) do
    fn ->
      is_ssl = ssl_socket?(socket)
      set_packet_mode(socket, :line, is_ssl)

      case socket_recv(socket, 0, read_timeout_ms, is_ssl) do
        {:ok, size_line} ->
          # Parse chunk size (hex number)
          size_str = size_line |> :binary.split(";") |> hd() |> trim_binary()

          case Integer.parse(size_str, 16) do
            {0, _} ->
              # Last chunk (size 0). Read trailer headers (lines until blank line).
              trailers = read_chunked_trailers(socket, is_ssl)
              if trailers == [], do: :eof, else: {:eof, trailers}

            {size, _} when size > 0 ->
              # Read chunk data
              set_packet_mode(socket, :raw, is_ssl)

              case socket_recv(socket, size, read_timeout_ms, is_ssl) do
                {:ok, chunk} ->
                  # Read trailing CRLF
                  socket_recv(socket, 2, 1000, is_ssl)
                  # Switch back to line mode for next chunk
                  set_packet_mode(socket, :line, is_ssl)
                  # Return chunk and next function
                  {:ok, chunk, create_chunked_stream_function(socket, read_timeout_ms)}

                {:error, reason} ->
                  {:error, reason}
              end

            _ ->
              {:error, :invalid_chunk_size}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Create streaming function for fixed content-length
  defp create_fixed_size_stream_function(socket, remaining, chunk_size, read_timeout_ms) do
    fn ->
      if remaining <= 0 do
        :eof
      else
        is_ssl = ssl_socket?(socket)
        set_packet_mode(socket, :raw, is_ssl)

        # Read up to chunk_size or remaining bytes, whichever is smaller
        to_read = min(remaining, chunk_size)

        case socket_recv(socket, to_read, read_timeout_ms, is_ssl) do
          {:ok, chunk} ->
            new_remaining = remaining - byte_size(chunk)

            {:ok, chunk,
             create_fixed_size_stream_function(socket, new_remaining, chunk_size, read_timeout_ms)}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  # ==============================================================================
  # STREAMING CLEANUP HELPER
  # ==============================================================================

  # Helper: Finalize collector and store partial result when size limit reached
  # This is used when we stop collecting but want to save what we've collected so far
  # NOTE: We don't stop the Agent here - it will be stopped by prepare_body_for_recording
  # after the recording Task retrieves the result
  defp finalize_and_store_partial(collector, result_pid) do
    Logger.debug(
      "Finalizing partial body collection: mode=#{collector.storage_mode}, size=#{collector.current_size}"
    )

    case ReactiveProxy.StreamingBodyCollector.finalize(collector) do
      {:ok, result} ->
        Logger.debug(
          "[FINALIZE PARTIAL] Successfully finalized partial body: #{result.size} bytes, storage_type=#{result.storage_type}, content_type=#{result.content_type}, is_truncated=#{result.is_truncated}"
        )

        Agent.update(result_pid, fn _ -> result end)

      {:error, reason} ->
        Logger.error(
          "[FINALIZE PARTIAL] Failed to finalize partial collector: #{inspect(reason)}, collector was in storage_mode=#{collector.storage_mode} with #{collector.current_size} bytes"
        )

        Agent.update(result_pid, fn _ -> nil end)
    end

    # Don't stop Agent - let prepare_body_for_recording handle it
    :ok
  end

  # Helper: Clean up streaming resources on error or stop
  # Cancels the collector (if not already cancelled) and stops the Agent process
  defp cleanup_streaming_resources(collector, result_pid, cancel_collector \\ true) do
    if cancel_collector do
      ReactiveProxy.StreamingBodyCollector.cancel(collector)
    end

    Agent.update(result_pid, fn _ -> nil end)
    Agent.stop(result_pid)
    :ok
  end

  # ==============================================================================
  # TEE STREAM FUNCTIONS - Stream to both upstream AND body collector
  # ==============================================================================

  # Tee stream for chunked encoding - reads chunks and writes to both collector and upstream
  defp create_tee_chunked_stream(socket, collector, result_pid, read_timeout_ms) do
    fn ->
      is_ssl = ssl_socket?(socket)
      set_packet_mode(socket, :line, is_ssl)

      case socket_recv(socket, 0, read_timeout_ms, is_ssl) do
        {:ok, size_line} ->
          process_tee_chunk_size(
            socket,
            size_line,
            collector,
            result_pid,
            is_ssl,
            read_timeout_ms
          )

        {:error, reason} ->
          cleanup_streaming_resources(collector, result_pid)
          {:error, reason}
      end
    end
  end

  defp process_tee_chunk_size(socket, size_line, collector, result_pid, is_ssl, read_timeout_ms) do
    size_str = size_line |> :binary.split(";") |> hd() |> trim_binary()

    case Integer.parse(size_str, 16) do
      {0, _} ->
        trailers = read_chunked_trailers(socket, is_ssl)
        finalize_and_store(collector, result_pid)
        if trailers == [], do: :eof, else: {:eof, trailers}

      {size, _} when size > 0 ->
        read_and_tee_chunk(socket, size, collector, result_pid, is_ssl, read_timeout_ms)

      _ ->
        cleanup_streaming_resources(collector, result_pid)
        {:error, :invalid_chunk_size}
    end
  end

  defp read_and_tee_chunk(socket, size, collector, result_pid, is_ssl, read_timeout_ms) do
    set_packet_mode(socket, :raw, is_ssl)

    case socket_recv(socket, size, read_timeout_ms, is_ssl) do
      {:ok, chunk} ->
        socket_recv(socket, 2, 1000, is_ssl)
        handle_tee_chunk_result(socket, chunk, collector, result_pid, read_timeout_ms)

      {:error, reason} ->
        cleanup_streaming_resources(collector, result_pid)
        {:error, reason}
    end
  end

  defp handle_tee_chunk_result(socket, chunk, collector, result_pid, read_timeout_ms) do
    case tee_to_collector(collector, chunk) do
      {:ok, updated_collector} ->
        next_fn =
          create_tee_chunked_stream(socket, updated_collector, result_pid, read_timeout_ms)

        {:ok, chunk, next_fn}

      {:stop_collecting, reason, updated_collector} ->
        Logger.warning(
          "Body collection stopped (#{inspect(reason)}), saving partial " <>
            "(#{updated_collector.current_size} bytes collected) and continuing with pure streaming"
        )

        finalize_and_store_partial(updated_collector, result_pid)
        next_fn = create_chunked_stream_function(socket, read_timeout_ms)
        {:ok, chunk, next_fn}
    end
  end

  # Tee stream for fixed content-length - reads in chunks and writes to both collector and upstream
  defp create_tee_fixed_stream(
         socket,
         total_size,
         bytes_read,
         chunk_size,
         collector,
         result_pid,
         read_timeout_ms
       ) do
    fn ->
      Logger.debug("[TEE] Generator called - bytes_read: #{bytes_read}/#{total_size}")

      if bytes_read >= total_size do
        # All bytes read, finalize collection
        Logger.debug("[TEE] All bytes read, finalizing collection")
        finalize_and_store(collector, result_pid)
        :eof
      else
        is_ssl = ssl_socket?(socket)
        set_packet_mode(socket, :raw, is_ssl)

        # Read up to chunk_size or remaining bytes
        to_read = min(total_size - bytes_read, chunk_size)

        Logger.debug(
          "[TEE] Reading #{to_read} bytes from client socket (#{bytes_read}/#{total_size})"
        )

        case socket_recv(socket, to_read, read_timeout_ms, is_ssl) do
          {:ok, chunk} ->
            chunk_size_actual = byte_size(chunk)
            new_bytes_read = bytes_read + chunk_size_actual

            Logger.debug(
              "[TEE] Read #{chunk_size_actual} bytes, total: #{new_bytes_read}/#{total_size}"
            )

            # TEE: Write to collector
            case tee_to_collector(collector, chunk) do
              {:ok, updated_collector} ->
                Logger.debug("[TEE] Chunk written to collector, returning for upstream")
                # Return chunk for upstream + continue
                next_fn =
                  create_tee_fixed_stream(
                    socket,
                    total_size,
                    new_bytes_read,
                    chunk_size,
                    updated_collector,
                    result_pid,
                    read_timeout_ms
                  )

                {:ok, chunk, next_fn}

              {:stop_collecting, reason, updated_collector} ->
                # Collection stopped (size limit reached), finalize partial and switch to pure streaming
                Logger.warning(
                  "[TEE] Body collection stopped at #{new_bytes_read} bytes: #{inspect(reason)}, saving partial (#{updated_collector.current_size} bytes collected) and switching to pure streaming"
                )

                finalize_and_store_partial(updated_collector, result_pid)

                next_fn =
                  create_fixed_size_stream_function(
                    socket,
                    total_size - new_bytes_read,
                    chunk_size,
                    read_timeout_ms
                  )

                {:ok, chunk, next_fn}
            end

          {:error, reason} ->
            Logger.error("[TEE] Failed to read from client socket: #{inspect(reason)}")
            cleanup_streaming_resources(collector, result_pid)
            {:error, reason}
        end
      end
    end
  end

  # Helper: Tee chunk to collector with error handling
  # Returns {:ok, updated_collector} or {:stop_collecting, reason, collector_with_partial_data}
  defp tee_to_collector(collector, chunk) do
    case ReactiveProxy.StreamingBodyCollector.add_chunk(collector, chunk) do
      {:ok, updated} ->
        {:ok, updated}

      {:stop_collecting, reason, updated_collector} ->
        # Collector decided to stop (e.g., size limit reached)
        # Returns the collector with all data collected up to the stopping point
        # DON'T cancel - the collector contains captured data that finalize_and_store_partial will save
        {:stop_collecting, reason, updated_collector}

      {:error, reason} ->
        Logger.error("Body collection error: #{inspect(reason)}, continuing proxy")
        ReactiveProxy.StreamingBodyCollector.cancel(collector)
        {:stop_collecting, reason, collector}
    end
  end

  # Helper: Finalize collector and store result in Agent
  defp finalize_and_store(collector, result_pid) do
    case ReactiveProxy.StreamingBodyCollector.finalize(collector) do
      {:ok, storage_result} ->
        Logger.debug(
          "Body collection completed: #{storage_result.storage_type}, size: #{storage_result.size}"
        )

        Agent.update(result_pid, fn _ -> storage_result end)

      {:error, reason} ->
        Logger.error("Failed to finalize body collection: #{inspect(reason)}")
        Agent.update(result_pid, fn _ -> nil end)
    end
  end

  # Helper to check if socket is SSL
  # SSL socket tuple structure varies by OTP version, so check first element
  defp ssl_socket?(socket) when is_tuple(socket), do: elem(socket, 0) == :sslsocket
  defp ssl_socket?(_), do: false

  # Helper to set packet mode for both TCP and SSL sockets
  defp set_packet_mode(socket, mode, true = _is_ssl), do: :ssl.setopts(socket, [{:packet, mode}])

  defp set_packet_mode(socket, mode, false = _is_ssl),
    do: :inet.setopts(socket, [{:packet, mode}])

  # Helper to recv from both TCP and SSL sockets
  defp socket_recv(socket, length, timeout, true = _is_ssl),
    do: :ssl.recv(socket, length, timeout)

  defp socket_recv(socket, length, timeout, false = _is_ssl),
    do: :gen_tcp.recv(socket, length, timeout)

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

      # Enrich auth_info so inbound_connection_id flows to exchange recording
      auth_info = Map.put(auth_info, :inbound_connection_id, inbound_id)

      request_data_with_user =
        request_data
        |> Map.put(:user_id, user_id)
        |> Map.put(:auth_info, auth_info)

      # Now read the body with tenant context (after authentication)
      case read_deferred_body(socket, request_data_with_user, tenant_id) do
        {:ok, request_data_with_body} ->
          conn_stats = %{request_count: 0, bytes_sent: 0, bytes_received: 0}
          handle_http_request(socket, request_data_with_body, conn_stats)

        {:error, reason} ->
          Logger.error("Failed to read request body: #{inspect(reason)}")
          send_error_response(socket, 400, "Bad Request - Failed to read body")
          close_connection(socket, inbound_id, :normal)
      end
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

  defp has_possible_routing_rules?(tenant_id, host) do
    case RuleEvaluator.get_evaluation_mode(tenant_id) do
      {:compiled, _module, _version} -> true
      :interpreted -> ReactiveProxy.RoutingRules.has_rules?(tenant_id, host)
    end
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

    case maybe_dispatch_streaming_ssl(
           ssl_socket,
           client_ip,
           tenant_id,
           user_id,
           auth_info,
           host,
           port
         ) do
      :handled ->
        # ByteFaithfulForward owned the connection and closed it; honor inbound
        # connection record close.
        close_connection(ssl_socket, inbound_id, :normal, conn_stats)

      :continue ->
        :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

        do_handle_http1_ssl_request_parse(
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

      {:fallback, raw_bytes} ->
        # T057a: byte-faithful detected a rule mutation / mock / spy / auto-mock
        # and handed back the already-read request bytes. Parse them in-place
        # and continue through the parse-reserialize SSL pipeline. We bypass
        # `parse_ssl_request/4` (which would re-read the socket and stall,
        # since the bytes are already consumed) and feed the bytes directly
        # to `parse_complete_raw_http_request/2`.
        case parse_complete_raw_http_request(raw_bytes, client_ip) do
          {:ok, request_data} ->
            dispatch_parsed_ssl_request(
              ssl_socket,
              request_data,
              host,
              port,
              client_ip,
              user_id,
              auth_info,
              tenant_id,
              conn_stats
            )

          {:error, reason} ->
            Logger.warning(
              "[streaming] SSL fallback parse failed for #{host}: #{inspect(reason)}"
            )

            send_ssl_error_response(ssl_socket, 400, "Bad Request - Invalid HTTP Format")
            close_connection(ssl_socket, inbound_id, :normal, conn_stats)
        end
    end
  end

  # FR-019a: HTTP/1.1 inside a TLS-terminated CONNECT-MITM tunnel uses the same
  # byte-faithful dispatch rules as plaintext HTTP/1.1. Auth has already happened
  # on the outer CONNECT request, so `auth_info` already carries `tenant_id` and
  # we only need to consult PathSelector. Returns `:handled` when the byte-faithful
  # path took ownership of the SSL socket, `:continue` when the caller should fall
  # through to the existing parse-reserialize path.
  defp maybe_dispatch_streaming_ssl(
         _ssl_socket,
         _client_ip,
         nil,
         _user_id,
         _auth_info,
         _host,
         _port
       ) do
    # No tenant context — cannot make a path decision. Fall through.
    emit_legacy_dispatch(:auth_undetermined, nil, :tls)
    :continue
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
        emit_legacy_dispatch(:path_selector_legacy, tenant_id, :tls)
        :continue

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
              {:fallback, raw_bytes} ->
                # FR-013 fallback (rule mutation, mock, spy, auto-mock) inside
                # an SSL tunnel: the byte-faithful path read but did not forward
                # the request bytes, then handed them back. The caller replays
                # them through the SSL parse-reserialize handler (see T057a).
                {:fallback, raw_bytes}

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

  defp do_handle_http1_ssl_request_parse(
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
    case parse_ssl_request(ssl_socket, client_ip, tenant_id, host) do
      {:ok, request_data} ->
        dispatch_parsed_ssl_request(
          ssl_socket,
          request_data,
          host,
          port,
          client_ip,
          user_id,
          auth_info,
          tenant_id,
          conn_stats
        )

      {:error, :closed} ->
        Logger.debug("SSL connection closed by client for #{host}")
        close_connection(ssl_socket, inbound_id, :normal, conn_stats)

      {:error, :timeout} ->
        Logger.debug("SSL connection idle timeout for #{host} (browser connection pool)")
        close_connection(ssl_socket, inbound_id, :idle_timeout, conn_stats)

      {:error, {:invalid_request, raw_data}} ->
        Logger.warning(
          "Invalid request format for #{host} - appears to be non-HTTP data: #{inspect(String.slice(raw_data || "", 0, 200))}"
        )

        send_ssl_error_response(ssl_socket, 400, "Bad Request - Invalid HTTP Format")
        close_connection(ssl_socket, inbound_id, :normal, conn_stats)

      {:error, reason} ->
        Logger.error("Failed to parse SSL request for #{host}: #{inspect(reason)}")
        send_ssl_error_response(ssl_socket, 400, "Bad Request")
        close_connection(ssl_socket, inbound_id, :normal, conn_stats)
    end
  end

  # Common continuation for both `parse_ssl_request/4` (live socket) and
  # the byte-faithful raw-bytes fallback path (T057a). Sets
  # `process_start_time` after parsing — parsing blocks on socket read for
  # keep-alive connections, so including it would inflate overhead.
  defp dispatch_parsed_ssl_request(
         ssl_socket,
         request_data,
         host,
         port,
         client_ip,
         user_id,
         auth_info,
         tenant_id,
         conn_stats
       ) do
    process_start_time = System.monotonic_time(:microsecond)

    request_data =
      request_data
      |> prepare_ssl_request_data(host, port)
      |> Map.put(:process_start_time, process_start_time)

    handle_ssl_test_matching(
      ssl_socket,
      request_data,
      host,
      port,
      client_ip,
      user_id,
      auth_info,
      tenant_id,
      conn_stats
    )
  end

  defp prepare_ssl_request_data(request_data, host, port) do
    {path, query_string} = extract_path_and_query_from_uri(request_data.uri)

    request_data
    |> Map.put(:client_protocol, "HTTP/1.1")
    |> Map.put(:scheme, "https")
    |> Map.put(:host, host)
    |> Map.put(:port, port)
    |> Map.put(:path, path)
    |> Map.put(:query_string, query_string)
  end

  defp handle_ssl_test_matching(
         ssl_socket,
         request_data,
         host,
         port,
         client_ip,
         user_id,
         auth_info,
         tenant_id,
         conn_stats
       ) do
    Logger.debug("[SSL] Processing as HTTP/1.1 for #{host}")
    start_time = System.monotonic_time(:microsecond)

    # Check inner request headers for auto-mock action (CREATE/UPDATE/DELETE headers are on the
    # actual HTTP request inside the SSL tunnel, not on the CONNECT request)
    {auto_mock_action, auth_info} =
      extract_auto_mock_action(request_data.headers, auth_info, tenant_id)

    # Skip test matching for bypassed hosts or auto-mock requests (need real upstream response)
    test_result =
      cond do
        auto_mock_action != nil ->
          {:error, :auto_mock}

        should_ignore_host?(host, tenant_id) ->
          {:error, :bypassed}

        true ->
          TestExecutor.execute(request_data, tenant_id)
      end

    case test_result do
      {:ok, mock_response} ->
        handle_ssl_mock_match(
          ssl_socket,
          request_data,
          mock_response,
          start_time,
          host,
          port,
          client_ip,
          user_id,
          auth_info,
          tenant_id,
          conn_stats
        )

      {:spy_and_continue, assert_info} ->
        Logger.info(
          "🔍 Spy test matched! Continuing with request for validation: #{assert_info.test_name}"
        )

        request_data_with_assert = Map.put(request_data, :spy_test_info, assert_info)

        process_normal_ssl_request(
          ssl_socket,
          request_data_with_assert,
          host,
          port,
          client_ip,
          user_id,
          auth_info,
          conn_stats
        )

      {:error, reason} ->
        Logger.debug(fn -> "❌ No test matched for HTTPS request: #{inspect(reason)}" end)

        process_normal_ssl_request(
          ssl_socket,
          request_data,
          host,
          port,
          client_ip,
          user_id,
          auth_info,
          conn_stats
        )
    end
  end

  defp handle_ssl_mock_match(
         ssl_socket,
         request_data,
         mock_response,
         start_time,
         host,
         port,
         client_ip,
         user_id,
         auth_info,
         tenant_id,
         conn_stats
       ) do
    response_time_us = System.monotonic_time(:microsecond) - start_time
    response = TestExecutor.create_response(mock_response)

    Logger.debug(
      "✅ Test matched by conditions! Returning mocked HTTPS response: #{response.status}"
    )

    # Send response immediately, record exchange after
    send_ssl_response_to_client(ssl_socket, response)

    record_mock_exchange(
      request_data,
      response,
      response_time_us,
      tenant_id,
      user_id,
      mock_response,
      auth_info
    )

    conn_stats = accumulate_inbound_stats(conn_stats, request_data, response)
    handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info, conn_stats)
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

  defp handle_http_request(socket, request_data, conn_stats) do
    # Final flag check before we touch the outbound pool. Catches the TOCTOU
    # window where a request passed the per-connection flag check (top of
    # handle_http_connection_loop or handle_http1_connection) but the operator
    # issued shutdown microseconds later. Returning 503 here avoids dispatching
    # an upstream request we may not have time to wait for, and prevents
    # non-idempotent side effects on the upstream for writes that would
    # otherwise be force-killed mid-response by phase 3/5 of the drain.
    if shutting_down?() do
      auth_info = request_data[:auth_info] || %{}
      inbound_id = Map.get(auth_info, :inbound_connection_id)

      Logger.info(
        "[proxy-shutdown] rejecting in-flight HTTP request with 503 before upstream dispatch — proxy shutting down"
      )

      send_error_response(socket, 503, "Service Unavailable - Proxy shutting down")
      close_connection(socket, inbound_id, :normal, conn_stats)
    else
      do_handle_http_request(socket, request_data, conn_stats)
    end
  end

  defp do_handle_http_request(socket, request_data, conn_stats) do
    # ALWAYS try test/mock matching first (just like routing rules)
    # This is the primary mechanism for test matching, not the Mock-ID header
    auth_info = request_data[:auth_info] || %{}
    tenant_id = Map.get(auth_info, :tenant_id)
    user_id = request_data[:user_id]
    # Extract host from headers (request_data doesn't have :host key for HTTP requests)
    host = get_header_value(request_data.headers, "Host") || ""

    # Add host, path, and query_string to request_data for TestMatcher (it expects these fields)
    {path, query_string} = extract_path_and_query_from_uri(request_data.uri)

    request_data_for_test_matching =
      request_data
      |> Map.put(:host, host)
      |> Map.put(:path, path)
      |> Map.put(:query_string, query_string)
      |> Map.put(:scheme, "http")

    # Check request headers for auto-mock action
    {auto_mock_action, auth_info} =
      extract_auto_mock_action(request_data.headers, auth_info, tenant_id)

    # Update request_data with the auto_mock_action and test matching fields
    # so they flow through to handle_http_success → maybe_trigger_auto_mock
    request_data =
      if auto_mock_action do
        {host_part, port} = parse_host_port_string(host)

        request_data
        |> Map.put(:auth_info, auth_info)
        |> Map.put(:host, host_part)
        |> Map.put(:port, port)
        |> Map.put(:path, path)
        |> Map.put(:query_string, query_string)
        |> Map.put(:scheme, "http")
      else
        request_data
      end

    # Try condition-based test matching first (skip for bypassed hosts and auto-mock requests)
    start_time = System.monotonic_time(:microsecond)

    test_result =
      cond do
        auto_mock_action != nil ->
          {:error, :auto_mock}

        should_ignore_host?(host, tenant_id) ->
          {:error, :bypassed}

        true ->
          TestExecutor.execute(request_data_for_test_matching, tenant_id)
      end

    case test_result do
      {:ok, mock_response} ->
        # Found a matching test based on conditions
        response_time_us = System.monotonic_time(:microsecond) - start_time
        response = TestExecutor.create_response(mock_response)

        Logger.debug(
          "✅ Test matched by conditions! Returning mocked response: #{response.status}"
        )

        # Send response immediately, record exchange after
        send_response_to_client(socket, response)

        record_mock_exchange(
          request_data,
          response,
          response_time_us,
          tenant_id,
          user_id,
          mock_response,
          auth_info
        )

        # Pass auth info for keep-alive connection reuse
        handle_http_connection_loop(socket, request_data, conn_stats)

      {:spy_and_continue, assert_info} ->
        # Found a matching spy test - let request proceed normally
        # but mark it for assertion evaluation after receiving response
        Logger.info(
          "🔍 Spy test matched! Continuing with request for validation: #{assert_info.test_name}"
        )

        # Add assertion info to request_data for post-response evaluation
        request_data_with_assert = Map.put(request_data, :spy_test_info, assert_info)

        handle_normal_http_request(socket, request_data_with_assert, conn_stats)

      {:error, reason} ->
        # No test match, continue with normal request processing
        Logger.debug(fn -> "❌ No test matched for HTTP request: #{inspect(reason)}" end)
        handle_normal_http_request(socket, request_data, conn_stats)
    end
  end

  defp process_normal_ssl_request(
         ssl_socket,
         request_data,
         host,
         port,
         client_ip,
         user_id,
         auth_info,
         conn_stats
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)
    settings = Settings.get_settings(tenant_id)
    websocket_enabled = Map.get(settings, :websocket_enabled, false)

    if websocket_enabled and WebSocketHandler.websocket_upgrade?(request_data.headers) do
      request_data_with_auth = Map.merge(request_data, %{auth_info: auth_info, user_id: user_id})
      handle_websocket_upgrade(ssl_socket, request_data_with_auth)
    else
      do_process_normal_ssl_request(
        ssl_socket,
        request_data,
        host,
        port,
        client_ip,
        user_id,
        auth_info,
        tenant_id,
        conn_stats
      )
    end
  end

  defp do_process_normal_ssl_request(
         ssl_socket,
         request_data,
         host,
         port,
         client_ip,
         user_id,
         auth_info,
         tenant_id,
         conn_stats
       ) do
    # Start timing request preparation (before upstream request)
    prep_start = System.monotonic_time(:microsecond)

    # Use debug level for hot path - info level logging is expensive under load
    Logger.debug(fn ->
      "🔓 INTERCEPTED HTTPS REQUEST: #{request_data.method} #{inspect(request_data.uri)} to #{host} from #{client_ip}"
    end)

    url = build_url_from_request(request_data, host, port)
    request_data_with_rules = apply_routing_rules_if_tenant(request_data, url, tenant_id)
    {final_host, final_port} = extract_transformed_host_port(request_data_with_rules, host, port)

    is_host_ignored = should_ignore_host?(host, tenant_id)
    should_record = determine_should_record(is_host_ignored, request_data_with_rules, tenant_id)

    log_passthrough_if_ignored(is_host_ignored, tenant_id, host)

    prepared_request =
      prepare_request_for_recording(
        should_record,
        request_data_with_rules,
        url,
        user_id,
        auth_info
      )

    # Emit request preparation telemetry
    prep_duration = System.monotonic_time(:microsecond) - prep_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :request_prep],
      %{duration: prep_duration},
      %{host: host, port: port, recording: should_record, tenant_id: tenant_id}
    )

    request_start_time = System.monotonic_time(:microsecond)
    Logger.debug("About to make upstream HTTPS request for #{final_host}")

    upstream_result =
      make_upstream_https_request(request_data_with_rules, final_host, final_port, tenant_id,
        client_socket: ssl_socket
      )

    Logger.debug("Upstream request result: #{inspect(upstream_result)}")

    auth_ctx = %{client_ip: client_ip, user_id: user_id, auth_info: auth_info}

    handle_ssl_upstream_result(
      upstream_result,
      ssl_socket,
      request_data,
      request_data_with_rules,
      prepared_request,
      should_record,
      tenant_id,
      request_start_time,
      host,
      port,
      auth_ctx,
      conn_stats
    )
  end

  defp apply_routing_rules_if_tenant(request_data, _url, nil), do: request_data

  defp apply_routing_rules_if_tenant(request_data, url, tenant_id),
    do: apply_routing_rules(request_data, url, tenant_id)

  defp extract_transformed_host_port(
         %{transformed_url: url} = _request_data,
         default_host,
         default_port
       )
       when is_binary(url) do
    case URI.parse(url) do
      %URI{host: new_host, port: new_port} when is_binary(new_host) ->
        port = new_port || if(String.starts_with?(url, "https://"), do: 443, else: 80)
        {new_host, port}

      _ ->
        {default_host, default_port}
    end
  end

  defp extract_transformed_host_port(_request_data, default_host, default_port),
    do: {default_host, default_port}

  defp determine_should_record(true = _is_ignored, _request_data, tenant_id) do
    Logger.debug("[determine_should_record] host is ignored for tenant=#{tenant_id}")
    false
  end

  defp determine_should_record(false, request_data_with_rules, tenant_id) do
    result1 = should_record_exchange(request_data_with_rules, tenant_id)
    result2 = should_record_based_on_rate_limit(tenant_id)
    result = result1 && result2

    Logger.debug(
      "[determine_should_record] tenant=#{tenant_id} should_record_exchange=#{result1} rate_limit=#{result2} final=#{result}"
    )

    result
  end

  defp log_passthrough_if_ignored(false, _tenant_id, _host), do: :ok
  defp log_passthrough_if_ignored(true, nil, _host), do: :ok

  defp log_passthrough_if_ignored(true, tenant_id, host) do
    Logger.info(
      "[HTTPS] Recording disabled for #{host} (recording mode: #{Settings.get_recording_mode(tenant_id)})"
    )

    PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
      type: :intentional,
      host: host,
      connection_count: 1
    })
  end

  defp prepare_request_for_recording(false, request_data_with_rules, url, user_id, _auth_info) do
    %{request_data: request_data_with_rules, url: url, user_id: user_id}
  end

  defp prepare_request_for_recording(true, request_data_with_rules, url, user_id, auth_info) do
    original_body_size = extract_streaming_body_size(request_data_with_rules.body)

    HttpExchangeRecorder.broadcast_request(
      request_data_with_rules,
      url,
      user_id,
      auth_info,
      original_body_size
    )
  end

  # Handle new 8-element tuple
  defp extract_streaming_body_size(
         {:stream, size_or_chunked, _socket, _collector, _result_pid, _read_timeout_ms,
          _initial_bytes_read, _buffer}
       )
       when is_integer(size_or_chunked),
       do: size_or_chunked

  # Handle old 6-element tuple for backwards compatibility
  defp extract_streaming_body_size(
         {:stream, size_or_chunked, _socket, _collector, _result_pid, _read_timeout_ms}
       )
       when is_integer(size_or_chunked),
       do: size_or_chunked

  defp extract_streaming_body_size(_body), do: nil

  defp handle_ssl_upstream_result(
         {:ok, {response, retry_count}},
         ssl_socket,
         _request_data,
         request_data_with_rules,
         prepared_request,
         should_record,
         tenant_id,
         request_start_time,
         host,
         port,
         auth_ctx,
         conn_stats
       ) do
    handle_successful_ssl_response(
      ssl_socket,
      response,
      request_data_with_rules,
      prepared_request,
      should_record,
      tenant_id,
      request_start_time,
      retry_count,
      host,
      port,
      auth_ctx,
      conn_stats
    )
  end

  defp handle_ssl_upstream_result(
         {:error, reason},
         ssl_socket,
         request_data,
         _request_data_with_rules,
         prepared_request,
         should_record,
         tenant_id,
         request_start_time,
         host,
         port,
         auth_ctx,
         conn_stats
       ) do
    handle_failed_ssl_response(
      ssl_socket,
      reason,
      request_data,
      prepared_request,
      should_record,
      tenant_id,
      request_start_time,
      host,
      port,
      auth_ctx,
      conn_stats
    )
  end

  # Helper functions for handle_successful_ssl_response complexity reduction

  # Log response info (redirects and standard responses)
  # Use debug level for hot path - info level logging is expensive under load
  defp log_response_info(response, host, request_data_with_rules) do
    if response.status in [301, 302, 303, 307, 308] do
      location = get_header_value(response.headers, "location")

      Logger.debug(fn ->
        "🔄 REDIRECT #{response.status} from #{host}: #{inspect(request_data_with_rules.uri)} -> #{location}"
      end)

      check_redirect_loop(request_data_with_rules, host, location)
    else
      Logger.debug(fn -> "🔒 UPSTREAM RESPONSE from #{host}: #{response.status}" end)
    end
  end

  # Normalize Mint headers from list of tuples to map with list values
  defp normalize_response_headers(response) do
    if is_list(response.headers) do
      headers_map = Enum.group_by(response.headers, fn {k, _v} -> k end, fn {_k, v} -> v end)
      %{response | headers: headers_map}
    else
      response
    end
  end

  # Add content-length header if body exists and not already streaming
  # For HEAD requests, preserve the upstream Content-Length (RFC 7231 §4.3.2)
  defp add_content_length_header(response, "HEAD"), do: response

  defp add_content_length_header(response, _method) do
    if Map.has_key?(response, :body_capture_result_pid) || is_nil(response.body) do
      response
    else
      content_length = byte_size(response.body)

      updated_headers =
        response.headers
        |> Map.delete("transfer-encoding")
        |> Map.put("content-length", [Integer.to_string(content_length)])

      %{response | headers: updated_headers}
    end
  end

  # Apply response transformations from routing rules
  defp maybe_apply_response_transformations(response, tenant_id, request_data_with_rules) do
    if tenant_id && request_data_with_rules[:routing_rules_applied] do
      request_id = request_data_with_rules[:request_id] || generate_request_id()

      {:ok, transformed_response} =
        RoutingRuleEngine.apply_response_transformations(response, request_id, tenant_id)

      Logger.debug("Applied response transformations for SSL request #{request_id}")
      transformed_response
    else
      response
    end
  end

  # Evaluate spy test assertions and return result
  defp evaluate_spy_assertions(
         should_record,
         request_data_with_rules,
         prepared_request,
         final_response,
         response_time,
         tenant_id
       ) do
    if should_record do
      if spy_test_info = Map.get(request_data_with_rules, :spy_test_info) do
        case Ash.get(Test, spy_test_info.test_id,
               actor: ReactiveProxy.SystemActor.new(),
               tenant: tenant_id
             ) do
          {:ok, test} ->
            {status, assertion_results, _duration, _test, _req, _resp, _tenant} =
              TestExecutor.evaluate_assertions_post_response(
                test,
                prepared_request,
                final_response,
                response_time,
                tenant_id
              )

            headers =
              prepared_request[:headers] ||
                (prepared_request[:request_data] && prepared_request[:request_data][:headers]) ||
                request_data_with_rules[:headers]

            seq_value = get_header_case_insensitive(headers, "reactive-proxy-test-seq")
            request_test_id = get_header_case_insensitive(headers, "reactive-proxy-test-id")

            %{
              status: status,
              test_id: spy_test_info.test_id,
              assertion_results: assertion_results,
              test_seq: seq_value,
              request_test_id: request_test_id
            }

          {:error, error} ->
            Logger.error(
              "[HTTPS] Failed to load test for assertion evaluation: #{inspect(error)}"
            )

            nil
        end
      else
        nil
      end
    else
      nil
    end
  end

  # Retrieve body from capture agent if needed
  defp retrieve_body_from_capture(response) do
    if Map.has_key?(response, :body_capture_result) &&
         (is_nil(response.body) || response.body == "") do
      # Extract the storage result - may be wrapped in {:ok, ...} tuple
      storage_result =
        case response.body_capture_result do
          {:ok, result} when is_map(result) -> result
          result when is_map(result) -> result
          other -> other
        end

      body =
        case storage_result do
          %{storage_type: :inline_text, content: text} when is_binary(text) ->
            text

          %{storage_type: :inline_binary, content: binary} when is_binary(binary) ->
            binary

          _ ->
            Logger.warning(
              "[SSL Response] Unknown storage result format: #{inspect(storage_result)}"
            )

            ""
        end

      # CRITICAL: If body was decompressed for storage, we need to recompress before sending
      # to client because the Content-Encoding header still indicates compression
      body = maybe_recompress_body(body, storage_result)

      %{response | body: body}
    else
      response
    end
  end

  defp handle_successful_ssl_response(
         ssl_socket,
         response,
         request_data_with_rules,
         prepared_request,
         should_record,
         tenant_id,
         request_start_time,
         retry_count,
         host,
         port,
         auth_ctx,
         conn_stats
       ) do
    # response_time here is the outbound (upstream) time only
    response_time = System.monotonic_time(:microsecond) - request_start_time

    # Start measuring response processing phase
    resp_proc_start = System.monotonic_time(:microsecond)

    # Normalize and prepare the response
    response = normalize_response_headers(response)

    # Log redirects or standard response
    log_response_info(response, host, request_data_with_rules)

    # Prepare response: add content-length, apply transformations
    # For HEAD requests, preserve upstream Content-Length (RFC 7231 §4.3.2)
    method = Map.get(request_data_with_rules, :method, "GET")
    response_with_content_length = add_content_length_header(response, method)

    final_response =
      maybe_apply_response_transformations(
        response_with_content_length,
        tenant_id,
        request_data_with_rules
      )

    # Measure body capture resolution
    body_capture_start = System.monotonic_time(:microsecond)

    # CRITICAL: Resolve body capture Agent BEFORE passing to async consumers
    # This reads from Agent once, stops it immediately, and stores result in :body_capture_result
    # Both recorder (async) and client sending can then use :body_capture_result safely
    final_response = resolve_and_cleanup_body_capture(final_response)

    body_capture_duration = System.monotonic_time(:microsecond) - body_capture_start

    # Measure spy assertion evaluation
    spy_eval_start = System.monotonic_time(:microsecond)

    # Evaluate spy assertions if applicable
    assertion_result =
      evaluate_spy_assertions(
        should_record,
        request_data_with_rules,
        prepared_request,
        final_response,
        response_time,
        tenant_id
      )

    spy_eval_duration = System.monotonic_time(:microsecond) - spy_eval_start

    # Add assertion result headers to the response BEFORE recording
    response_to_record = maybe_add_assertion_headers(final_response, assertion_result)

    # Emit response processing telemetry
    resp_proc_duration = System.monotonic_time(:microsecond) - resp_proc_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :response_processing],
      %{
        total: resp_proc_duration,
        body_capture: body_capture_duration,
        spy_eval: spy_eval_duration,
        # Recording moved to after response send — always 0 here
        record_async: 0
      },
      %{
        host: host,
        port: port,
        recording: should_record,
        has_spy: assertion_result != nil,
        tenant_id: tenant_id
      }
    )

    # Send response to client (unless already streamed)
    # Compute response_time_us just before sending (full proxy time)
    full_response_time_us = compute_response_time_us(request_data_with_rules)

    unless Map.get(final_response, :headers_sent, false) do
      response_to_send = retrieve_body_from_capture(final_response)

      # Apply assertion headers if body was retrieved separately
      final_response_to_send =
        prepare_response_for_send(
          response_to_send,
          final_response,
          response_to_record,
          assertion_result
        )

      # Measure response send time
      send_start = System.monotonic_time(:microsecond)
      send_ssl_response_to_client(ssl_socket, final_response_to_send)
      send_duration = System.monotonic_time(:microsecond) - send_start

      body_size = response_body_size(final_response_to_send.body)

      :telemetry.execute(
        [:reactive_proxy, :hot_path, :response_send],
        %{duration: send_duration, body_size: body_size},
        %{host: host, port: port, status: response.status, tenant_id: tenant_id}
      )

      # Emit request_complete telemetry AFTER response is sent to client
      emit_request_complete_telemetry(request_data_with_rules, host, port, response.status)
    end

    # Compute proxy overhead
    proxy_overhead_us = compute_proxy_overhead_us(full_response_time_us, response_time)

    if proxy_overhead_us do
      :telemetry.execute(
        [:reactive_proxy, :hot_path, :proxy_overhead],
        %{duration: proxy_overhead_us},
        %{tenant_id: tenant_id, protocol: :http1}
      )
    end

    # Emit total_request telemetry with full proxy time
    if full_response_time_us do
      :telemetry.execute(
        [:reactive_proxy, :hot_path, :total_request],
        %{duration: full_response_time_us},
        %{host: host, port: port, status: response.status, tenant_id: tenant_id}
      )
    end

    # Record exchange async
    prepared_request_with_timing =
      prepared_request
      |> Map.put(:proxy_overhead_us, proxy_overhead_us)
      |> Map.put(:response_time_us, full_response_time_us)

    maybe_record_exchange(
      should_record,
      prepared_request_with_timing,
      response_to_record,
      response_time,
      retry_count,
      assertion_result
    )

    # Trigger auto-mock creation/update if headers were present
    maybe_trigger_auto_mock(
      auth_ctx.auth_info,
      prepared_request_with_timing,
      request_data_with_rules,
      tenant_id
    )

    # Log passthrough stats if not recording
    if not should_record do
      record_passthrough_stats(
        tenant_id,
        prepared_request,
        final_response,
        response_time,
        "rate_limited_http"
      )
    end

    # Accumulate inbound stats and continue handling more requests on this SSL connection
    %{client_ip: client_ip, user_id: user_id, auth_info: auth_info} = auth_ctx
    conn_stats = accumulate_inbound_stats(conn_stats, request_data_with_rules, final_response)
    handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info, conn_stats)
  end

  # Helper to record exchange with assertion info
  defp maybe_record_exchange(
         false,
         _prepared_request,
         _response_to_record,
         _response_time,
         _retry_count,
         _assertion_result
       ),
       do: :ok

  defp maybe_record_exchange(
         true,
         prepared_request,
         response_to_record,
         response_time,
         retry_count,
         assertion_result
       ) do
    prepared_request_with_assertion =
      enrich_prepared_request_with_assertion(
        prepared_request,
        assertion_result,
        response_to_record,
        response_time
      )

    HttpExchangeRecorder.record_exchange_async(
      prepared_request_with_assertion,
      response_to_record,
      response_time,
      retry_count
    )
  end

  # Extract auto-mock action from headers, filter by tenant settings, handle deletes immediately.
  # Returns {action | nil, updated_auth_info}.
  defp extract_auto_mock_action(headers, auth_info, tenant_id) do
    auto_mock_action =
      case TestMatcher.check_test_header(headers) do
        {:auto_create, test_id, opts} -> {:create, test_id, opts}
        {:auto_update, test_id, update_info} -> {:update, test_id, update_info}
        {:auto_delete, test_id, types} -> {:delete, test_id, types}
        _ -> nil
      end

    auto_mock_action = filter_auto_mock_by_tenant_settings(auto_mock_action, tenant_id)

    # Handle delete immediately (no need to wait for exchange recording)
    auto_mock_action =
      case auto_mock_action do
        {:delete, test_id, types} ->
          start_auto_mock_task(fn ->
            AutoMockCreator.delete_mocks(test_id, tenant_id, types)
          end)

          nil

        other ->
          other
      end

    auth_info =
      if auto_mock_action do
        Map.put(auth_info, :auto_mock_action, auto_mock_action)
      else
        Map.delete(auth_info, :auto_mock_action)
      end

    {auto_mock_action, auth_info}
  end

  # Filter auto-mock action based on tenant settings
  defp filter_auto_mock_by_tenant_settings(nil, _tenant_id), do: nil

  defp filter_auto_mock_by_tenant_settings({:create, _test_id, _opts} = action, tenant_id) do
    if Settings.get_auto_mock_create_enabled(tenant_id), do: action, else: nil
  end

  defp filter_auto_mock_by_tenant_settings({:update, _test_id, _update_info} = action, tenant_id) do
    if Settings.get_auto_mock_update_enabled(tenant_id), do: action, else: nil
  end

  defp filter_auto_mock_by_tenant_settings({:delete, _test_id, _types} = action, tenant_id) do
    if Settings.get_auto_mock_delete_enabled(tenant_id), do: action, else: nil
  end

  # Trigger auto-mock creation/update after exchange is recorded
  defp maybe_trigger_auto_mock(auth_info, prepared_request, request_data, tenant_id) do
    case Map.get(auth_info, :auto_mock_action) do
      {:create, test_id, opts} ->
        exchange_id = prepared_request[:record_id]

        start_auto_mock_task(fn ->
          case wait_for_exchange(exchange_id, tenant_id) do
            :ok ->
              create_opts =
                [request_data: request_data]
                |> maybe_put_opt(:types, opts[:types])
                |> maybe_put_opt(:include_url, opts[:include_url])
                |> maybe_put_opt(:exclude_url, opts[:exclude_url])
                |> maybe_put_opt(:spy_url, opts[:spy_url])
                |> maybe_put_opt(:mock_url, opts[:mock_url])
                |> maybe_put_opt(:labels, opts[:labels])
                |> maybe_put_opt(:delay, opts[:delay])

              AutoMockCreator.create_test(
                exchange_id,
                test_id,
                tenant_id,
                create_opts
              )

            :timeout ->
              Logger.error(
                "[AutoMock] Timed out waiting for exchange #{exchange_id}, skipping create"
              )
          end
        end)

      {:update, test_id, update_info} ->
        exchange_id = prepared_request[:record_id]
        labels = Map.get(update_info, :labels, %{})
        types = Map.get(update_info, :types)
        delay = Map.get(update_info, :delay)

        start_auto_mock_task(fn ->
          case wait_for_exchange(exchange_id, tenant_id) do
            :ok ->
              update_opts =
                [request_data: request_data, labels: labels]
                |> maybe_put_opt(:types, types)
                |> maybe_put_opt(:delay, delay)

              AutoMockCreator.update_mock(
                exchange_id,
                test_id,
                tenant_id,
                update_opts
              )

            :timeout ->
              Logger.error(
                "[AutoMock] Timed out waiting for exchange #{exchange_id}, skipping update"
              )
          end
        end)

      _ ->
        :ok
    end
  end

  defp start_auto_mock_task(fun) do
    case Task.Supervisor.start_child(ReactiveProxy.TaskSupervisor, fun) do
      {:ok, _pid} -> :ok
      {:error, reason} -> Logger.error("[AutoMock] Failed to start task: #{inspect(reason)}")
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, :labels, map) when map_size(map) == 0, do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  # Polls for an exchange to exist in the database with exponential backoff.
  # Used to wait for async exchange recording to complete before auto-mock operations.
  # Max wait: 8 attempts with 100ms initial delay doubling up to 2000ms cap = ~9.1 seconds total.
  @exchange_poll_attempts 8
  @exchange_poll_initial_ms 100

  defp wait_for_exchange(exchange_id, tenant_id) do
    wait_for_exchange(exchange_id, tenant_id, 1, @exchange_poll_initial_ms)
  end

  defp wait_for_exchange(exchange_id, tenant_id, attempt, delay_ms)
       when attempt <= @exchange_poll_attempts do
    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, exchange} when not is_nil(exchange) ->
        :ok

      _ ->
        Process.sleep(delay_ms)
        wait_for_exchange(exchange_id, tenant_id, attempt + 1, min(delay_ms * 2, 2_000))
    end
  end

  defp wait_for_exchange(exchange_id, _tenant_id, _attempt, _delay_ms) do
    Logger.warning(
      "[AutoMock] Exchange #{exchange_id} not found after #{@exchange_poll_attempts} attempts"
    )

    :timeout
  end

  defp enrich_prepared_request_with_assertion(prepared_request, nil, _response, _response_time),
    do: prepared_request

  defp enrich_prepared_request_with_assertion(
         prepared_request,
         assertion_result,
         response,
         response_time
       ) do
    Map.update(prepared_request, :spy_test_info, nil, fn
      nil ->
        nil

      info ->
        Map.merge(info, %{
          assertion_status: assertion_result.status,
          assertion_results: assertion_result.assertion_results,
          evaluation_duration: 0,
          response_snapshot: build_response_snapshot_for_spy(response, response_time)
        })
    end)
  end

  # Helper to prepare final response for sending
  defp prepare_response_for_send(
         response_to_send,
         final_response,
         _response_to_record,
         assertion_result
       )
       when response_to_send != final_response do
    if assertion_result do
      add_assertion_result_headers(response_to_send, assertion_result)
    else
      response_to_send
    end
  end

  defp prepare_response_for_send(
         _response_to_send,
         _final_response,
         response_to_record,
         _assertion_result
       ) do
    response_to_record
  end

  defp response_body_size(nil), do: 0
  defp response_body_size(body) when is_binary(body), do: byte_size(body)
  defp response_body_size(body) when is_list(body), do: IO.iodata_length(body)
  defp response_body_size(_body), do: 0

  # Compute full proxy time in microseconds (from request arrival to now).
  # Call just before starting to send the response to the client.
  defp compute_response_time_us(request_data) do
    case Map.get(request_data, :process_start_time) do
      nil -> nil
      process_start_time_us -> System.monotonic_time(:microsecond) - process_start_time_us
    end
  end

  # Compute proxy overhead in microseconds.
  defp compute_proxy_overhead_us(response_time_us, outbound_time_us)
       when is_integer(response_time_us) and is_integer(outbound_time_us) do
    max(response_time_us - outbound_time_us, 0)
  end

  defp compute_proxy_overhead_us(_, _), do: nil

  defp emit_request_complete_telemetry(request_data_with_rules, host, port, status) do
    case Map.get(request_data_with_rules, :process_start_time) do
      nil ->
        :ok

      process_start_time ->
        complete_duration = System.monotonic_time(:microsecond) - process_start_time

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :request_complete],
          %{duration: complete_duration},
          %{host: host, port: port, status: status}
        )
    end
  end

  defp handle_failed_ssl_response(
         ssl_socket,
         reason,
         request_data,
         prepared_request,
         should_record,
         _tenant_id,
         request_start_time,
         host,
         port,
         auth_ctx,
         conn_stats
       ) do
    # response_time here is the outbound (upstream) time only
    response_time = System.monotonic_time(:microsecond) - request_start_time

    # Protocol rejections are policy-driven (already logged as warnings at rejection site)
    unless reason in [:protocol_not_allowed, :bridge_not_allowed] do
      Logger.warning("Upstream HTTPS request failed for #{host}: #{inspect(reason)}")
    end

    # Determine appropriate error code based on the error type
    {status_code, status_text} = determine_error_status(reason)

    # Format error body based on Accept header
    {content_type, format} =
      determine_error_content_type(request_data.headers)

    error_body = format_error_body(status_code, status_text, reason, format)

    # Compute full proxy time before sending error response
    full_response_time_us = compute_response_time_us(request_data)

    # Only record failure if recording is enabled
    if should_record do
      prepared_request_with_timing =
        prepared_request
        |> Map.put(:response_time_us, full_response_time_us)
        |> Map.put(
          :proxy_overhead_us,
          compute_proxy_overhead_us(full_response_time_us, response_time)
        )

      HttpExchangeRecorder.record_failed_exchange_async(
        prepared_request_with_timing,
        reason,
        response_time,
        status_code,
        error_body,
        content_type
      )
    end

    # Record certificate error if it's an SSL/TLS error
    maybe_record_upstream_certificate_error(
      reason,
      request_data,
      prepared_request
    )

    # Create and send error response to client
    error_response = %Response{
      status: status_code,
      headers: %{"content-type" => [content_type]},
      body: error_body
    }

    send_ssl_response_to_client(ssl_socket, error_response)

    # Emit request_complete telemetry AFTER error response is sent
    # Use process_start_time (set before auth) for full proxy overhead measurement
    if process_start_time = Map.get(request_data, :process_start_time) do
      complete_duration = System.monotonic_time(:microsecond) - process_start_time

      :telemetry.execute(
        [:reactive_proxy, :hot_path, :request_complete],
        %{duration: complete_duration},
        %{host: host, port: port, status: status_code}
      )
    end

    # Accumulate inbound stats and continue handling more requests on this SSL connection
    %{client_ip: client_ip, user_id: user_id, auth_info: auth_info} = auth_ctx
    conn_stats = accumulate_inbound_stats(conn_stats, request_data, error_response)
    handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info, conn_stats)
  end

  defp handle_normal_http_request(socket, request_data, conn_stats) do
    auth_info = Map.get(request_data, :auth_info, %{})
    tenant_id = Map.get(auth_info, :tenant_id)

    # Check if WebSocket upgrade is requested — protocol check happens in handle_websocket_upgrade
    if WebSocketHandler.websocket_upgrade?(request_data.headers) do
      handle_websocket_upgrade(socket, request_data)
    else
      # Check if this is an HTTP/2 upgrade request (h2c)
      # and if tenant allows HTTP/2
      if ProtocolDetector.has_h2c_upgrade?(request_data.headers) do
        handle_h2c_upgrade_request(socket, request_data, tenant_id, conn_stats)
      else
        handle_regular_http_request(socket, request_data, conn_stats)
      end
    end
  end

  defp handle_h2c_upgrade_request(socket, request_data, tenant_id, conn_stats) do
    # The legacy parse-and-reserialize H2 handler that previously serviced
    # h2c upgrades has been retired (feature 024 T074). When this h1 path
    # sees an h2c upgrade we strip the upgrade headers and process the
    # request as plain HTTP/1.1; tenants that want an honoured h2c upgrade
    # go through the streaming H1 forwarder, which performs the upgrade
    # via `Streaming.H2cUpgrade` and hands off to `H2HolderCodec`.
    Logger.debug(fn ->
      "[HTTP/2] Stripping h2c upgrade headers (tenant=#{inspect(tenant_id)}); " <>
        "legacy upgrade path retired (T074)"
    end)

    filtered_headers =
      Enum.reject(request_data.headers, fn {key, _value} ->
        String.downcase(key) in ["upgrade", "http2-settings", "connection"]
      end)

    updated_headers = [{"connection", "keep-alive"} | filtered_headers]
    updated_request_data = %{request_data | headers: updated_headers}
    handle_regular_http_request(socket, updated_request_data, conn_stats)
  end

  defp handle_regular_http_request(socket, request_data, conn_stats) do
    auth_info = Map.get(request_data, :auth_info, %{})
    tenant_id = Map.get(auth_info, :tenant_id)
    url = build_url(request_data)
    host = extract_host_from_url(url)

    # Check if host has routing rules (cached check)
    has_rules = has_possible_routing_rules?(tenant_id, host)

    cond do
      # If host has rules, always intercept and apply them (even if in bypass list)
      has_rules ->
        {request_data, url} = apply_http_routing_rules(request_data, tenant_id)

        do_handle_regular_http_request(
          socket,
          request_data,
          url,
          auth_info,
          tenant_id,
          conn_stats
        )

      # If no rules and host is in bypass list, passthrough without processing
      should_ignore_host?(host, tenant_id) ->
        handle_passthrough_http(socket, request_data, url, auth_info, conn_stats)

      # No rules and not bypassed, normal processing
      true ->
        {request_data, url} = apply_http_routing_rules(request_data, tenant_id)

        do_handle_regular_http_request(
          socket,
          request_data,
          url,
          auth_info,
          tenant_id,
          conn_stats
        )
    end
  end

  defp apply_http_routing_rules(request_data, nil) do
    url = build_url(request_data)
    {request_data, url}
  end

  defp apply_http_routing_rules(request_data, tenant_id) do
    url = build_url(request_data)
    result = apply_routing_rules(request_data, url, tenant_id)

    # Only log if URL actually changed
    if result[:transformed_url] && result[:transformed_url] != url do
      Logger.info("HTTP request transformed: #{url} -> #{result[:transformed_url]}")
    end

    final_url = result[:transformed_url] || build_url(result)
    {result, final_url}
  end

  defp do_handle_regular_http_request(socket, request_data, url, auth_info, tenant_id, conn_stats) do
    # Start timing request preparation
    prep_start = System.monotonic_time(:microsecond)

    # Extract host from URL to check if it should be ignored
    host = extract_host_from_url(url)
    is_host_ignored = should_ignore_host?(host, tenant_id)

    # Check recording conditions - skip if host is ignored
    should_record =
      if is_host_ignored do
        false
      else
        result1 = should_record_exchange(request_data, tenant_id)
        result2 = should_record_based_on_rate_limit(tenant_id)
        result1 && result2
      end

    Logger.debug(
      "[do_handle_regular_http_request] tenant=#{tenant_id} host=#{host} is_host_ignored=#{is_host_ignored} should_record=#{should_record}"
    )

    # Log passthrough stats if host is ignored
    log_passthrough_if_ignored(is_host_ignored, tenant_id, host)

    user_id = Map.get(request_data, :user_id)

    prepared_request =
      prepare_http_request_for_recording(request_data, url, user_id, auth_info, should_record)

    # Emit request preparation telemetry
    prep_duration = System.monotonic_time(:microsecond) - prep_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :request_prep],
      %{duration: prep_duration},
      %{host: host, recording: should_record, tenant_id: tenant_id}
    )

    request_start_time = System.monotonic_time(:microsecond)

    case make_upstream_request(request_data, url, tenant_id, client_socket: socket) do
      {:ok, {response, retry_count}} ->
        # response_time here is the outbound (upstream) time only
        response_time = System.monotonic_time(:microsecond) - request_start_time

        handle_http_success(
          socket,
          request_data,
          prepared_request,
          response,
          retry_count,
          response_time,
          tenant_id,
          should_record,
          conn_stats
        )

      {:error, reason} ->
        # response_time here is the outbound (upstream) time only
        response_time = System.monotonic_time(:microsecond) - request_start_time

        handle_http_error(
          socket,
          request_data,
          prepared_request,
          reason,
          response_time,
          tenant_id,
          should_record,
          conn_stats
        )
    end
  end

  defp prepare_http_request_for_recording(request_data, url, user_id, auth_info, true) do
    original_body_size = extract_streaming_body_size(request_data)

    HttpExchangeRecorder.broadcast_request(
      request_data,
      url,
      user_id,
      auth_info,
      original_body_size
    )
  end

  defp prepare_http_request_for_recording(request_data, url, user_id, _auth_info, false) do
    %{request_data: request_data, url: url, user_id: user_id}
  end

  defp handle_http_success(
         socket,
         request_data,
         prepared_request,
         response,
         retry_count,
         response_time,
         tenant_id,
         should_record,
         conn_stats
       ) do
    # Start measuring response processing phase
    resp_proc_start = System.monotonic_time(:microsecond)

    response = normalize_response_headers(response)
    log_redirect_if_applicable(response, request_data)

    method = Map.get(request_data, :method, "GET")
    response_with_content_length = add_content_length_to_response(response, method)

    final_response =
      apply_http_response_transformations(response_with_content_length, request_data, tenant_id)

    # Measure body capture resolution
    body_capture_start = System.monotonic_time(:microsecond)

    # CRITICAL: Resolve body capture Agent BEFORE passing to async consumers
    final_response = resolve_and_cleanup_body_capture(final_response)

    body_capture_duration = System.monotonic_time(:microsecond) - body_capture_start

    was_streamed = Map.get(final_response, :headers_sent, false)

    # Measure spy assertion evaluation
    spy_eval_start = System.monotonic_time(:microsecond)

    assertion_result =
      evaluate_http_spy_assertions(
        request_data,
        prepared_request,
        final_response,
        response_time,
        tenant_id,
        should_record
      )

    spy_eval_duration = System.monotonic_time(:microsecond) - spy_eval_start

    response_to_record = maybe_add_assertion_headers(final_response, assertion_result)

    # Emit response processing telemetry
    resp_proc_duration = System.monotonic_time(:microsecond) - resp_proc_start
    host = extract_host_from_url(build_url(request_data))

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :response_processing],
      %{
        total: resp_proc_duration,
        body_capture: body_capture_duration,
        spy_eval: spy_eval_duration,
        # Recording moved to after response send — always 0 here
        record_async: 0
      },
      %{
        host: host,
        recording: should_record,
        has_spy: assertion_result != nil,
        tenant_id: tenant_id
      }
    )

    # Compute full proxy time just before sending response to client
    full_response_time_us = compute_response_time_us(request_data)

    # Measure response send
    send_start = System.monotonic_time(:microsecond)

    send_http_response_unless_streamed(
      socket,
      final_response,
      response_to_record,
      assertion_result,
      was_streamed
    )

    unless was_streamed do
      send_duration = System.monotonic_time(:microsecond) - send_start
      body_size = response_body_size(final_response.body)

      :telemetry.execute(
        [:reactive_proxy, :hot_path, :response_send],
        %{duration: send_duration, body_size: body_size},
        %{host: host, status: response.status, tenant_id: tenant_id}
      )
    end

    # Compute proxy overhead
    proxy_overhead_us = compute_proxy_overhead_us(full_response_time_us, response_time)

    if proxy_overhead_us do
      :telemetry.execute(
        [:reactive_proxy, :hot_path, :proxy_overhead],
        %{duration: proxy_overhead_us},
        %{tenant_id: tenant_id, protocol: :http1}
      )
    end

    # Emit total_request telemetry with full proxy time
    if full_response_time_us do
      :telemetry.execute(
        [:reactive_proxy, :hot_path, :total_request],
        %{duration: full_response_time_us},
        %{url: build_url(request_data), status: response.status, tenant_id: tenant_id}
      )
    end

    # Record exchange async
    prepared_request_with_timing =
      prepared_request
      |> Map.put(:proxy_overhead_us, proxy_overhead_us)
      |> Map.put(:response_time_us, full_response_time_us)

    record_http_exchange_if_enabled(
      prepared_request_with_timing,
      response_to_record,
      assertion_result,
      response_time,
      retry_count,
      tenant_id,
      should_record
    )

    # Trigger auto-mock creation/update after exchange is recorded (HTTP path)
    auth_info = Map.get(request_data, :auth_info, %{})

    maybe_trigger_auto_mock(
      auth_info,
      prepared_request_with_timing,
      request_data,
      tenant_id
    )

    record_passthrough_if_not_recording(
      tenant_id,
      prepared_request,
      final_response,
      response_time,
      should_record
    )

    # Track inbound connection stats
    conn_stats = accumulate_inbound_stats(conn_stats, request_data, final_response)

    # Emit request_complete telemetry AFTER response is sent to client (HTTP path)
    if process_start_time = Map.get(request_data, :process_start_time) do
      complete_duration = System.monotonic_time(:microsecond) - process_start_time
      url = build_url(request_data)

      :telemetry.execute(
        [:reactive_proxy, :hot_path, :request_complete],
        %{duration: complete_duration},
        %{url: url, status: response.status}
      )
    end

    handle_http_connection_loop(socket, request_data, conn_stats)
  end

  defp log_redirect_if_applicable(%{status: status} = response, request_data)
       when status in [301, 302, 303, 307, 308] do
    url = build_url(request_data)
    location = get_header_value(response.headers, "location")
    Logger.info("🔄 REDIRECT #{status}: #{url} -> #{location}")

    host = extract_host_from_url(url)
    check_redirect_loop(request_data, host, location)
  end

  defp log_redirect_if_applicable(_response, _request_data), do: :ok

  # For HEAD requests, preserve the upstream Content-Length (RFC 7231 §4.3.2)
  defp add_content_length_to_response(response, "HEAD"), do: response

  defp add_content_length_to_response(%{body_capture_result_pid: _} = response, _method),
    do: response

  defp add_content_length_to_response(%{body: body} = response, _method) when not is_nil(body) do
    content_length = byte_size(body)

    updated_headers =
      response.headers
      |> Map.delete("transfer-encoding")
      |> Map.put("content-length", [Integer.to_string(content_length)])

    %{response | headers: updated_headers}
  end

  defp add_content_length_to_response(response, _method), do: response

  defp apply_http_response_transformations(response, request_data, tenant_id)
       when not is_nil(tenant_id) and is_map_key(request_data, :routing_rules_applied) do
    if request_data[:routing_rules_applied] do
      request_id = request_data[:request_id] || generate_request_id()

      {:ok, transformed_response} =
        RoutingRuleEngine.apply_response_transformations(response, request_id, tenant_id)

      Logger.debug("Applied response transformations for request #{request_id}")
      transformed_response
    else
      response
    end
  end

  defp apply_http_response_transformations(response, _request_data, _tenant_id), do: response

  defp evaluate_http_spy_assertions(
         _request_data,
         _prepared_request,
         _response,
         _response_time,
         _tenant_id,
         false
       ),
       do: nil

  defp evaluate_http_spy_assertions(
         request_data,
         prepared_request,
         response,
         response_time,
         tenant_id,
         true
       ) do
    case Map.get(request_data, :spy_test_info) do
      nil ->
        nil

      spy_test_info ->
        do_evaluate_spy_assertions(
          spy_test_info,
          prepared_request,
          response,
          response_time,
          tenant_id
        )
    end
  end

  defp do_evaluate_spy_assertions(
         spy_test_info,
         prepared_request,
         response,
         response_time,
         tenant_id
       ) do
    case Ash.get(Test, spy_test_info.test_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, test} ->
        {status, assertion_results, _evaluation_duration, _test, _request, _response, _tenant_id} =
          TestExecutor.evaluate_assertions_post_response(
            test,
            prepared_request,
            response,
            response_time,
            tenant_id
          )

        headers =
          prepared_request[:headers] ||
            (prepared_request[:request_data] && prepared_request[:request_data][:headers])

        seq_value = get_header_case_insensitive(headers, "reactive-proxy-test-seq")
        request_test_id = get_header_case_insensitive(headers, "reactive-proxy-test-id")

        %{
          status: status,
          test_id: spy_test_info.test_id,
          assertion_results: assertion_results,
          test_seq: seq_value,
          request_test_id: request_test_id
        }

      {:error, error} ->
        Logger.error("[HTTP] Failed to load test for assertion evaluation: #{inspect(error)}")
        nil
    end
  end

  defp maybe_add_assertion_headers(response, nil), do: response

  defp maybe_add_assertion_headers(response, assertion_result),
    do: add_assertion_result_headers(response, assertion_result)

  defp record_http_exchange_if_enabled(
         _prepared_request,
         _response,
         _assertion_result,
         _response_time,
         _retry_count,
         _tenant_id,
         false
       ),
       do: :ok

  defp record_http_exchange_if_enabled(
         prepared_request,
         response_to_record,
         assertion_result,
         response_time,
         retry_count,
         _tenant_id,
         true
       ) do
    prepared_request_with_assertion =
      add_assertion_to_prepared_request(
        prepared_request,
        assertion_result,
        response_to_record,
        response_time
      )

    HttpExchangeRecorder.record_exchange_async(
      prepared_request_with_assertion,
      response_to_record,
      response_time,
      retry_count
    )
  end

  defp add_assertion_to_prepared_request(prepared_request, nil, _response, _response_time),
    do: prepared_request

  defp add_assertion_to_prepared_request(
         prepared_request,
         assertion_result,
         response_to_record,
         response_time
       ) do
    Map.update(prepared_request, :spy_test_info, nil, fn
      nil ->
        nil

      info ->
        Map.merge(info, %{
          assertion_status: assertion_result.status,
          assertion_results: assertion_result.assertion_results,
          evaluation_duration: 0,
          response_snapshot: build_response_snapshot_for_spy(response_to_record, response_time)
        })
    end)
  end

  defp record_passthrough_if_not_recording(
         tenant_id,
         prepared_request,
         response,
         response_time,
         false
       ) do
    record_passthrough_stats(
      tenant_id,
      prepared_request,
      response,
      response_time,
      "rate_limited_http"
    )
  end

  defp record_passthrough_if_not_recording(
         _tenant_id,
         _prepared_request,
         _response,
         _response_time,
         true
       ),
       do: :ok

  defp send_http_response_unless_streamed(
         _socket,
         final_response,
         _response_to_record,
         _assertion_result,
         true
       ) do
    Logger.debug(
      "[send_http_response_unless_streamed] Response already streamed (status=#{final_response.status}), #{final_response.streamed_bytes} bytes"
    )
  end

  defp send_http_response_unless_streamed(
         socket,
         final_response,
         response_to_record,
         assertion_result,
         false
       ) do
    Logger.debug(
      "[send_http_response_unless_streamed] Sending buffered response (status=#{final_response.status})"
    )

    response_to_send = retrieve_body_from_capture_if_needed(final_response)

    Logger.debug(
      "[HTTP Response] Final response body size: #{byte_size(response_to_send.body || "")} bytes"
    )

    final_response_to_send =
      prepare_final_response_to_send(
        response_to_send,
        final_response,
        response_to_record,
        assertion_result
      )

    send_response_to_client(socket, final_response_to_send)
  end

  defp retrieve_body_from_capture_if_needed(
         %{body_capture_result: capture_result, body: body} = response
       )
       when is_nil(body) or body == "" do
    Logger.debug("[HTTP Response] Retrieving body from pre-resolved capture result")

    # Unwrap {:ok, result} if needed
    storage_result =
      case capture_result do
        {:ok, result} when is_map(result) -> result
        result when is_map(result) -> result
        other -> other
      end

    case extract_body_from_storage_result(storage_result) do
      {:ok, body} ->
        # CRITICAL: If body was decompressed for storage, we need to recompress before sending
        # to client because the Content-Encoding header still indicates compression
        body = maybe_recompress_body(body, storage_result)
        %{response | body: body}

      {:error, reason} ->
        # File read or storage extraction failed - return 500 error
        Logger.error(
          "[HTTP Response] CRITICAL: Cannot retrieve body from storage: #{inspect(reason)}"
        )

        %{
          response
          | status: 500,
            body: "Internal Server Error: Failed to retrieve response body from storage",
            headers: [{"content-type", "text/plain"}]
        }
    end
  end

  defp retrieve_body_from_capture_if_needed(response) do
    Logger.debug(
      "[HTTP Response] Sending response with body directly: #{byte_size(response.body || "")} bytes"
    )

    response
  end

  defp extract_body_from_storage_result(%{storage_type: :inline_text, content: text_content})
       when is_binary(text_content) do
    Logger.debug("[HTTP Response] Retrieved inline_text body: #{byte_size(text_content)} bytes")
    {:ok, text_content}
  end

  defp extract_body_from_storage_result(%{storage_type: :inline_binary, content: binary_content})
       when is_binary(binary_content) do
    Logger.debug(
      "[HTTP Response] Retrieved inline_binary body: #{byte_size(binary_content)} bytes"
    )

    {:ok, binary_content}
  end

  defp extract_body_from_storage_result(%{storage_type: :file, file_path: file_path})
       when is_binary(file_path) do
    Logger.debug("[HTTP Response] Reading body from file: #{file_path}")

    case File.read(file_path) do
      {:ok, content} ->
        Logger.debug("[HTTP Response] Retrieved file body: #{byte_size(content)} bytes")
        {:ok, content}

      {:error, reason} ->
        Logger.error(
          "[HTTP Response] CRITICAL: Failed to read body file #{file_path}: #{inspect(reason)}"
        )

        {:error, {:file_read_failed, file_path, reason}}
    end
  end

  defp extract_body_from_storage_result(storage_result) do
    Logger.warning("[HTTP Response] Unknown storage result format: #{inspect(storage_result)}")
    {:error, {:unknown_storage_format, storage_result}}
  end

  # Recompress body if it was decompressed for storage
  # This ensures the client receives the body in the format indicated by Content-Encoding
  defp maybe_recompress_body(body, %{was_decompressed: true, content_encoding: encoding})
       when is_binary(body) and is_binary(encoding) and encoding != "" do
    Logger.debug(
      "[HTTP Response] Recompressing body with encoding '#{encoding}' (#{byte_size(body)} bytes)"
    )

    case ReactiveProxy.Compression.compress(body, encoding) do
      {:ok, compressed} ->
        Logger.debug(
          "[HTTP Response] Recompressed body: #{byte_size(body)} -> #{byte_size(compressed)} bytes"
        )

        compressed

      {:error, reason} ->
        Logger.warning(
          "[HTTP Response] Failed to recompress body with '#{encoding}': #{inspect(reason)}, sending uncompressed"
        )

        body
    end
  end

  defp maybe_recompress_body(body, _storage_result), do: body

  defp prepare_final_response_to_send(
         response_to_send,
         final_response,
         response_to_record,
         assertion_result
       ) do
    if response_to_send != final_response do
      maybe_add_assertion_headers(response_to_send, assertion_result)
    else
      response_to_record
    end
  end

  defp handle_http_error(
         socket,
         request_data,
         prepared_request,
         reason,
         response_time,
         _tenant_id,
         should_record,
         conn_stats
       ) do
    # Protocol rejections are policy-driven (already logged as warnings at rejection site)
    unless reason in [:protocol_not_allowed, :bridge_not_allowed] do
      Logger.error("Failed to make upstream request: #{inspect(reason)}")
    end

    {status_code, status_text} = determine_error_status(reason)
    Logger.debug("Error #{inspect(reason)} mapped to #{status_code} #{status_text}")
    Logger.debug("Determined status for error: #{status_code} #{status_text}")

    {content_type, format} = determine_error_content_type(request_data.headers)
    error_body = format_error_body(status_code, status_text, reason, format)

    record_http_error_if_enabled(
      prepared_request,
      reason,
      response_time,
      status_code,
      error_body,
      content_type,
      should_record
    )

    maybe_record_upstream_certificate_error(reason, request_data, prepared_request)

    send_error_response(socket, status_code, status_text, request_data.headers, reason)

    # Track inbound connection stats (error responses count too)
    conn_stats = accumulate_inbound_stats(conn_stats, request_data, %{body: error_body})

    # Emit request_complete telemetry AFTER error response is sent (HTTP path)
    if process_start_time = Map.get(request_data, :process_start_time) do
      complete_duration = System.monotonic_time(:microsecond) - process_start_time
      url = build_url(request_data)

      :telemetry.execute(
        [:reactive_proxy, :hot_path, :request_complete],
        %{duration: complete_duration},
        %{url: url, status: status_code}
      )
    end

    handle_http_connection_loop(socket, request_data, conn_stats)
  end

  defp record_http_error_if_enabled(
         prepared_request,
         reason,
         response_time,
         status_code,
         error_body,
         content_type,
         true
       ) do
    HttpExchangeRecorder.record_failed_exchange_async(
      prepared_request,
      reason,
      response_time,
      status_code,
      error_body,
      content_type
    )
  end

  defp record_http_error_if_enabled(
         _prepared_request,
         _reason,
         _response_time,
         _status_code,
         _error_body,
         _content_type,
         false
       ),
       do: :ok

  # Handle HTTP/1.1 keep-alive connections by reading and processing the next request
  # Uses cached auth from the first request on the connection (no per-request re-authentication)
  defp handle_http_connection_loop(socket, request_data, conn_stats) do
    # Update last activity timestamp after completing a request
    touch_connection_activity()

    client_ip = get_client_ip(socket)
    inbound_id = get_in(request_data, [:auth_info, :inbound_connection_id])

    # If the proxy is shutting down, do not read another request from this
    # keep-alive connection: the previous response has already been written, so
    # this is a clean point to close. The shutdown coordinator may also call
    # :gen_tcp.shutdown/2 on this socket from the outside to abort handlers
    # that have already entered :gen_tcp.recv below.
    if shutting_down?() do
      Logger.info(
        "[proxy-shutdown] HTTP/1.1 keep-alive loop bailing after completed request (client=#{inspect(client_ip)})"
      )

      close_connection(socket, inbound_id, :normal, conn_stats)
    else
      handle_http_connection_loop_continue(
        socket,
        request_data,
        conn_stats,
        client_ip,
        inbound_id
      )
    end
  end

  defp handle_http_connection_loop_continue(
         socket,
         request_data,
         conn_stats,
         client_ip,
         inbound_id
       ) do
    # Extract cached auth from previous request on this connection
    cached_user_id = Map.get(request_data, :user_id)
    cached_auth_info = Map.get(request_data, :auth_info)

    # CRITICAL: Reset socket to :http_bin packet mode for HTTP parsing
    # The socket may have been set to :raw mode after reading a request body
    :inet.setopts(socket, [{:packet, :http_bin}, {:packet_size, 65_536}])

    # Try to read the next HTTP request headers from the socket (body deferred)
    # If the client closed the connection or sent Connection: close, this will fail gracefully
    case read_http_request_headers_from_socket(socket, nil, client_ip) do
      {:ok, next_request_data} ->
        Logger.debug("HTTP keep-alive: received next request on connection")

        # Use cached auth if available (connection already authenticated)
        if cached_user_id && cached_auth_info do
          process_request_with_cached_auth(
            socket,
            next_request_data,
            cached_user_id,
            cached_auth_info,
            conn_stats
          )
        else
          # Fallback: no cached auth, authenticate normally
          process_request(socket, next_request_data, nil)
        end

      {:error, :closed} ->
        Logger.debug("HTTP connection closed by client (normal keep-alive termination)")
        close_connection(socket, inbound_id, :normal, conn_stats)

      {:error, :timeout} ->
        Logger.debug("HTTP connection timed out waiting for next request")
        close_connection(socket, inbound_id, :idle_timeout, conn_stats)

      {:error, reason} ->
        Logger.debug("HTTP connection ended: #{inspect(reason)}")
        close_connection(socket, inbound_id, :normal, conn_stats)
    end
  end

  # Process request using cached auth from connection (no re-authentication)
  defp process_request_with_cached_auth(socket, request_data, user_id, auth_info, conn_stats) do
    process_start_time = System.monotonic_time(:microsecond)
    request_data = Map.put(request_data, :process_start_time, process_start_time)

    # Add cached auth to request_data
    request_data_with_user =
      request_data
      |> Map.put(:user_id, user_id)
      |> Map.put(:auth_info, auth_info)

    # Set tenant_id in Logger metadata
    tenant_id = Map.get(auth_info, :tenant_id)
    if tenant_id, do: Logger.metadata(ten_id: String.slice(tenant_id, 0, 8))

    case request_data.method do
      "CONNECT" ->
        setup_duration = System.monotonic_time(:microsecond) - process_start_time

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :connect_setup],
          %{duration: setup_duration},
          %{method: "CONNECT", client_ip: request_data.client_ip, tenant_id: tenant_id}
        )

        handle_connect_request(socket, request_data_with_user, nil)

      _ ->
        # Now read the body with tenant context (using cached auth)
        case read_deferred_body(socket, request_data_with_user, tenant_id) do
          {:ok, request_data_with_body} ->
            handle_http_request(socket, request_data_with_body, conn_stats)

          {:error, reason} ->
            Logger.error("Failed to read request body (cached auth): #{inspect(reason)}")
            send_error_response(socket, 400, "Bad Request - Failed to read body")

            close_connection(
              socket,
              Map.get(auth_info, :inbound_connection_id),
              :normal,
              conn_stats
            )
        end
    end
  end

  defp handle_passthrough_http(socket, request_data, url, auth_info, conn_stats) do
    Logger.debug("🔓 PASSTHROUGH HTTP request to ignored host: #{url}")

    tenant_id = Map.get(auth_info, :tenant_id)
    {host, port} = extract_host_port_from_url(url)

    tracking_ctx = %{
      tenant_id: tenant_id,
      host: host,
      port: port,
      client_ip: get_client_ip(socket),
      request_start_time: if(tenant_id, do: System.monotonic_time(:microsecond), else: nil)
    }

    case make_upstream_request(request_data, url, tenant_id, client_socket: socket) do
      {:ok, {response, _retry_count}} ->
        handle_passthrough_success(socket, request_data, response, url, tracking_ctx, conn_stats)

      {:error, reason} ->
        handle_passthrough_error(
          socket,
          request_data,
          reason,
          tracking_ctx,
          conn_stats,
          auth_info
        )
    end
  end

  defp extract_host_port_from_url(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) -> {host, port || 80}
      _ -> {"unknown", 80}
    end
  end

  defp handle_passthrough_success(socket, request_data, response, url, tracking_ctx, conn_stats) do
    was_streamed = Map.get(response, :headers_sent, false)
    emit_passthrough_telemetry(tracking_ctx, request_data, url, response, :success)

    final_response =
      apply_passthrough_response_transformations(response, request_data, tracking_ctx.tenant_id)

    # Resolve and cleanup Agent before sending
    final_response = resolve_and_cleanup_body_capture(final_response)

    send_passthrough_response(socket, final_response, was_streamed)

    # Track inbound connection stats (passthrough responses count too)
    conn_stats = accumulate_inbound_stats(conn_stats, request_data, final_response)

    handle_http_connection_loop(socket, request_data, conn_stats)
  end

  defp handle_passthrough_error(socket, request_data, reason, tracking_ctx, conn_stats, auth_info) do
    # Protocol rejections are policy-driven (already logged as warnings at rejection site)
    unless reason in [:protocol_not_allowed, :bridge_not_allowed] do
      Logger.error("Failed to make passthrough request: #{inspect(reason)}")
    end

    emit_passthrough_telemetry(tracking_ctx, request_data, nil, nil, :error)
    maybe_record_upstream_certificate_error(reason, request_data, nil)

    {status_code, status_text} = determine_error_status(reason)
    {content_type, format} = determine_error_content_type(request_data.headers)
    error_body = format_error_body(status_code, status_text, reason, format)

    send_error_response(socket, status_code, status_text, request_data.headers, reason)

    # Record the failed passthrough exchange (after sending response to minimize client latency)
    tenant_id = tracking_ctx.tenant_id

    if tenant_id && should_record_exchange(request_data, tenant_id) &&
         should_record_based_on_rate_limit(tenant_id) do
      user_id = Map.get(request_data, :user_id)
      url = build_url(request_data)

      response_time =
        if tracking_ctx.request_start_time,
          do: System.monotonic_time(:microsecond) - tracking_ctx.request_start_time,
          else: nil

      normalized_request_data = normalize_request_headers(request_data)

      prepared_request =
        HttpExchangeRecorder.broadcast_request(
          normalized_request_data,
          url,
          user_id,
          auth_info,
          nil
        )

      HttpExchangeRecorder.record_failed_exchange_async(
        prepared_request,
        inspect(reason),
        response_time,
        status_code,
        error_body,
        content_type
      )
    end

    # Track inbound connection stats (passthrough error responses count too)
    conn_stats = accumulate_inbound_stats(conn_stats, request_data, %{body: error_body})

    handle_http_connection_loop(socket, request_data, conn_stats)
  end

  defp emit_passthrough_telemetry(%{tenant_id: nil}, _request_data, _url, _response, _status),
    do: :ok

  defp emit_passthrough_telemetry(
         %{request_start_time: nil},
         _request_data,
         _url,
         _response,
         _status
       ),
       do: :ok

  defp emit_passthrough_telemetry(ctx, request_data, url, response, status) do
    response_time_us = System.monotonic_time(:microsecond) - ctx.request_start_time

    {bytes_sent, bytes_received, status_code} =
      case status do
        :success ->
          sent = calculate_request_bytes(request_data, url)
          received = calculate_response_bytes(response)
          {sent, received, response.status}

        :error ->
          {0, 0, 502}
      end

    :telemetry.execute(
      [:reactive_proxy, :passthrough, :http],
      %{
        count: 1,
        response_time_us: response_time_us,
        bytes_sent: bytes_sent,
        bytes_received: bytes_received
      },
      %{
        tenant_id: ctx.tenant_id,
        host: ctx.host,
        port: ctx.port,
        client_ip: ctx.client_ip,
        timestamp: System.system_time(:millisecond),
        status_code: status_code
      }
    )
  end

  defp calculate_request_bytes(request_data, url) do
    byte_size(request_data.method <> " " <> url <> " HTTP/1.1\r\n") +
      estimate_headers_size(request_data.headers) +
      byte_size(request_data.body || "")
  end

  defp calculate_response_bytes(response) do
    byte_size("HTTP/1.1 #{response.status}\r\n") +
      estimate_headers_size(response.headers) +
      byte_size(response.body || "")
  end

  defp apply_passthrough_response_transformations(response, _request_data, nil), do: response

  defp apply_passthrough_response_transformations(response, request_data, tenant_id) do
    if request_data[:routing_rules_applied] do
      request_id = request_data[:request_id] || generate_request_id()

      {:ok, transformed} =
        RoutingRuleEngine.apply_response_transformations(response, request_id, tenant_id)

      Logger.debug("Applied response transformations for passthrough request #{request_id}")
      transformed
    else
      response
    end
  end

  defp send_passthrough_response(_socket, response, true = _was_streamed) do
    Logger.debug(
      "Passthrough response already streamed to client (#{response.streamed_bytes} bytes)"
    )
  end

  defp send_passthrough_response(socket, response, false = _was_streamed) do
    response_to_send = resolve_captured_body(response)
    send_response_to_client(socket, response_to_send)
  end

  defp resolve_captured_body(response) do
    if Map.has_key?(response, :body_capture_result) &&
         (is_nil(response.body) || response.body == "") do
      Logger.debug(
        "[Passthrough] Resolving captured body, storage_result: #{inspect(response.body_capture_result)}"
      )

      body = resolve_storage_result(response.body_capture_result)
      %{response | body: body}
    else
      Logger.debug(
        "[Passthrough] No body_capture_result or body already present (#{byte_size(response.body || "")} bytes)"
      )

      response
    end
  end

  defp resolve_storage_result(%{storage_type: :inline_text, content: content})
       when is_binary(content) do
    Logger.debug("[Passthrough] Using inline_text body: #{byte_size(content)} bytes")
    content
  end

  defp resolve_storage_result(%{storage_type: :inline_binary, content: content})
       when is_binary(content) do
    Logger.debug("[Passthrough] Using inline_binary body: #{byte_size(content)} bytes")
    content
  end

  defp resolve_storage_result(%{storage_type: :file, file_path: file_path})
       when is_binary(file_path) do
    Logger.debug("[Passthrough] Reading body from file: #{file_path}")

    case File.read(file_path) do
      {:ok, content} ->
        Logger.debug("[Passthrough] File body read: #{byte_size(content)} bytes")
        content

      {:error, reason} ->
        Logger.error("[Passthrough] Failed to read body file #{file_path}: #{inspect(reason)}")

        ""
    end
  end

  defp resolve_storage_result(other) do
    Logger.warning(
      "[Passthrough] Unknown storage format, returning empty body: #{inspect(other)}"
    )

    ""
  end

  # Resolve body from capture Agent and stop the Agent
  # Call this ONCE before passing response to async consumers
  defp resolve_and_cleanup_body_capture(%{body_capture_result_pid: pid} = response)
       when is_pid(pid) do
    # Read the result from Agent
    result =
      try do
        Agent.get(pid, & &1)
      catch
        :exit, _ -> nil
      end

    # Stop the Agent immediately - we have the data
    try do
      Agent.stop(pid, :normal, 5000)
    catch
      :exit, _ -> :ok
    end

    # Store resolved result and remove the pid
    response
    |> Map.put(:body_capture_result, result)
    |> Map.delete(:body_capture_result_pid)
  end

  defp resolve_and_cleanup_body_capture(response), do: response

  defp handle_websocket_upgrade(socket, request_data) do
    Logger.debug("WebSocket upgrade request detected")
    upgrade_start = System.monotonic_time(:microsecond)

    inbound_is_ssl = ssl_socket?(socket)
    auth_info = Map.get(request_data, :auth_info, %{})
    tenant_id = Map.get(auth_info, :tenant_id)
    user_id = Map.get(request_data, :user_id)

    Logger.debug("WebSocket auth_info: #{inspect(auth_info)}")
    Logger.debug("WebSocket tenant_id: #{inspect(tenant_id)}, user_id: #{inspect(user_id)}")

    # Inbound policy is ALWAYS based on the real client connection type — never the
    # X-Forwarded-Proto header — so a remote client cannot bypass a tenant's
    # allowed_inbound_protocols by spoofing a forwarded header.
    ws_protocol = if inbound_is_ssl, do: :wss, else: :ws
    allowed_inbound = Settings.get_allowed_inbound_protocols_set(tenant_id)
    ws_allowed = MapSet.member?(allowed_inbound, ws_protocol)

    # Upstream URL scheme may honor X-Forwarded-Proto, but ONLY when the inbound
    # request came from a loopback peer — i.e. reactive_proxy is deployed behind
    # a same-host TLS terminator (Caddy, Nginx). From any non-loopback client,
    # the header is ignored to prevent scheme spoofing.
    upstream_is_ssl =
      inbound_is_ssl or TrustedForwardedProto.https?(request_data)

    if ws_allowed do
      process_websocket_upgrade(
        socket,
        request_data,
        upstream_is_ssl,
        tenant_id,
        user_id,
        auth_info,
        upgrade_start
      )
    else
      Logger.warning(
        "Protocol not allowed: tenant=#{tenant_id} protocol=#{ws_protocol} client_ip=#{request_data.client_ip}"
      )

      :telemetry.execute(
        [:reactive_proxy, :websocket, :rejected],
        %{count: 1},
        %{tenant_id: tenant_id, reason: :disabled}
      )

      reject_websocket_upgrade(socket, request_data, tenant_id, user_id, auth_info)
    end
  end

  defp process_websocket_upgrade(
         socket,
         request_data,
         is_ssl,
         tenant_id,
         user_id,
         auth_info,
         upgrade_start
       ) do
    url = build_websocket_url(request_data, is_ssl)
    Logger.debug("WebSocket upgrade to: #{url}")

    session_attrs =
      build_websocket_session_attrs(socket, request_data, url, tenant_id, user_id, auth_info)

    session_id = session_attrs.session_id

    # Track upstream connection time - connect FIRST, before DB write
    connect_start = System.monotonic_time(:microsecond)

    # Attempt WebSocket upgrade BEFORE DB write (DB was causing 412ms blocking!)
    case WebSocketHandler.upgrade_connection(
           socket,
           url,
           request_data.headers,
           session_id,
           tenant_id
         ) do
      {:ok, ws_session} ->
        connect_duration = System.monotonic_time(:microsecond) - connect_start

        # Record session via buffer (non-blocking, handles batching under load)
        WebSocketRecorder.record_session_buffered(session_attrs)

        upgrade_duration = System.monotonic_time(:microsecond) - upgrade_start

        :telemetry.execute(
          [:reactive_proxy, :websocket, :upgrade],
          %{
            duration: upgrade_duration,
            db_duration: 0,
            connect_duration: connect_duration
          },
          %{tenant_id: tenant_id, url: url, session_id: session_id}
        )

        :telemetry.execute(
          [:reactive_proxy, :websocket, :connection],
          %{count: 1},
          %{tenant_id: tenant_id, status: :connected}
        )

        Logger.debug("WebSocket upgrade successful for session #{session_id}")

        # Update connection type to WebSocket
        update_connection_type(:websocket)

        # Send 101 Switching Protocols response to client
        response_headers = Map.get(ws_session, :response_headers, [])
        send_websocket_upgrade_response(socket, response_headers)

        # Record connection async (don't block)
        headers_map = Map.new(request_data.headers)

        Task.start(fn ->
          WebSocketRecorder.record_connection(session_id, headers_map)
        end)

        # Create minimal session struct for handler (only needs session_id)
        session = %{session_id: session_id}

        # Handle the WebSocket connection in the current process
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        handle_websocket_connection(socket, ws_session, session, tenant_id, inbound_id)

      {:error, reason} ->
        :telemetry.execute(
          [:reactive_proxy, :websocket, :upgrade_failed],
          %{count: 1},
          %{tenant_id: tenant_id, reason: inspect(reason)}
        )

        Logger.warning("WebSocket upgrade failed: #{inspect(reason)}")

        send_error_response(
          socket,
          502,
          "WebSocket Upgrade Failed",
          request_data.headers,
          reason
        )

        # Record the failed WebSocket upgrade (after sending response to minimize client latency)
        if tenant_id && should_record_exchange(request_data, tenant_id) &&
             should_record_based_on_rate_limit(tenant_id) do
          upgrade_duration = System.monotonic_time(:microsecond) - upgrade_start
          normalized_request_data = normalize_request_headers(request_data)

          prepared_request =
            HttpExchangeRecorder.broadcast_request(
              normalized_request_data,
              url,
              user_id,
              auth_info,
              nil
            )

          error_message = "WebSocket upgrade failed: #{inspect(reason)}"

          HttpExchangeRecorder.record_failed_exchange_async(
            prepared_request,
            error_message,
            upgrade_duration,
            502,
            "WebSocket Upgrade Failed",
            "text/plain"
          )
        end
    end
  end

  defp build_websocket_session_attrs(socket, request_data, url, tenant_id, user_id, auth_info) do
    client_port = get_client_port(socket)
    headers_map = normalize_headers_to_map(request_data.headers)
    query_params = parse_url_query_params(url)

    %{
      session_id: generate_session_id(),
      tenant_id: tenant_id,
      client_ip: request_data.client_ip,
      client_port: client_port,
      upstream_url: url,
      query_params: query_params,
      upstream_host: extract_host_from_url(url),
      upstream_port: extract_port_from_url(url),
      protocol: if(String.starts_with?(url, "wss"), do: "wss", else: "ws"),
      headers: headers_map,
      metadata: %{user_id: user_id, auth_info: auth_info},
      inbound_connection_id: Map.get(auth_info, :inbound_connection_id)
    }
  end

  defp get_client_port(socket) do
    case get_socket_peername(socket) do
      {:ok, {_ip, port}} -> port
      _ -> 8888
    end
  end

  defp normalize_headers_to_map(headers) when is_list(headers), do: Map.new(headers)
  defp normalize_headers_to_map(headers), do: headers

  # Normalize request headers to a map for exchange recording, PRESERVING the
  # original header-name casing (CONNECT and passthrough requests carry headers
  # as tuples with original case). Same-name/different-case duplicates fold
  # under the first-seen casing (last value wins, matching the prior
  # map-collapse semantics). Recorded-exchange readers compare case-insensitively.
  defp normalize_request_headers(%{headers: headers} = request_data)
       when is_list(headers) or is_map(headers) do
    normalized =
      Enum.reduce(headers, %{}, fn {k, v}, acc ->
        k = to_string(k)
        lower = String.downcase(k)

        case Enum.find(Map.keys(acc), fn ek -> String.downcase(ek) == lower end) do
          nil -> Map.put(acc, k, v)
          existing -> Map.put(acc, existing, v)
        end
      end)

    %{request_data | headers: normalized}
  end

  defp normalize_request_headers(request_data), do: request_data

  # Like normalize_request_headers/1 but also lowercases header NAMES.
  #
  # Every other recording path stores lowercase keys (the intercepted H1 path
  # downcases header names while parsing), and consumers — including the system
  # tests — look headers up by lowercase key via case-sensitive
  # `request_headers->>'x-...'`. The CONNECT failure path, however, reads raw
  # wire-cased names via the `:http_bin` parser, so without this an exchange
  # recorded for a failed CONNECT (e.g. connection refused) is keyed with
  # wire-case names (`X-Test-Id`) and can't be found by those lookups.
  defp downcase_request_headers(%{headers: headers} = request_data)
       when is_list(headers) or is_map(headers) do
    normalized =
      Enum.reduce(headers, %{}, fn {k, v}, acc ->
        Map.put_new(acc, String.downcase(to_string(k)), v)
      end)

    %{request_data | headers: normalized}
  end

  defp downcase_request_headers(request_data), do: request_data

  defp parse_url_query_params(url) do
    case URI.parse(url) do
      %URI{query: query} when is_binary(query) -> URI.decode_query(query)
      _ -> %{}
    end
  end

  defp reject_websocket_upgrade(socket, request_data, tenant_id, user_id, auth_info) do
    Logger.warning(
      "[WebSocket] WebSocket support is disabled for tenant #{tenant_id}, rejecting upgrade"
    )

    url = build_websocket_url(request_data)
    maybe_record_websocket_rejection(request_data, tenant_id, user_id, auth_info, url)
    inbound_id = Map.get(auth_info, :inbound_connection_id)
    send_websocket_forbidden_response(socket, inbound_id)
  end

  defp maybe_record_websocket_rejection(request_data, tenant_id, user_id, auth_info, url) do
    should_record = should_record_exchange(request_data, tenant_id)

    Logger.debug("[WebSocket] Recording enabled: #{should_record} for tenant #{tenant_id}")

    if should_record do
      Logger.info("[WebSocket] Recording rejected upgrade for #{url}")

      prepared_request =
        HttpExchangeRecorder.broadcast_request(request_data, url, user_id, auth_info, nil)

      error_reason = "WebSocket support is disabled for this tenant"

      HttpExchangeRecorder.record_failed_exchange_async(
        prepared_request,
        error_reason,
        0,
        403,
        error_reason,
        "text/plain"
      )

      Logger.info("[WebSocket] Rejected upgrade recorded to database")
    end
  end

  defp send_websocket_forbidden_response(socket, inbound_id) do
    response = """
    HTTP/1.1 403 Forbidden\r
    Content-Type: text/plain\r
    Content-Length: 49\r
    Connection: close\r
    \r
    WebSocket support is disabled for this tenant.
    """

    send_to_socket(socket, response)
    close_connection(socket, inbound_id, :normal)
    :ok
  end

  defp send_websocket_upgrade_response(socket, headers) do
    # Build the 101 Switching Protocols response
    response = "HTTP/1.1 101 Switching Protocols\r\n"

    # Add the response headers
    header_lines = Enum.map_join(headers, "\r\n", fn {name, value} -> "#{name}: #{value}" end)

    full_response = response <> header_lines <> "\r\n\r\n"

    send_to_socket(socket, full_response)
  end

  defp handle_websocket_connection(client_socket, ws_session, session, tenant_id, inbound_id) do
    Logger.debug("Managing WebSocket connection for session #{session.session_id}")

    # Get the upstream socket from Mint connection
    upstream_socket = Mint.HTTP.get_socket(ws_session.upstream_conn)
    Logger.debug("[WS #{session.session_id}] Got upstream socket: #{inspect(upstream_socket)}")

    # Set upstream socket to active mode (handle both TCP and SSL)
    # Note: SSL socket tuple structure varies by OTP version, so check first element
    case upstream_socket do
      socket when is_tuple(socket) and elem(socket, 0) == :sslsocket ->
        :ssl.setopts(upstream_socket, [{:active, true}, {:packet, :raw}])

      port when is_port(port) ->
        :inet.setopts(upstream_socket, [{:active, true}, {:packet, :raw}])
    end

    # Set client socket to active mode (handle both TCP and SSL)
    case client_socket do
      socket when is_tuple(socket) and elem(socket, 0) == :sslsocket ->
        :ssl.setopts(client_socket, [{:packet, :raw}, {:active, true}])

      port when is_port(port) ->
        :inet.setopts(client_socket, [{:packet, :raw}, {:active, true}])
    end

    Logger.debug(
      "WebSocket connection established - parsing and recording frames bidirectionally"
    )

    # Register the loop pid as the protocol-aware shutdown target so the proxy
    # shutdown coordinator can deliver a Close(1001) frame on its way out.
    set_connection_shutdown_target({:websocket, self()})

    # Main WebSocket loop - parse frames and record traffic
    websocket_loop(
      client_socket,
      upstream_socket,
      ws_session,
      session.session_id,
      tenant_id,
      inbound_id
    )
  end

  defp websocket_loop(
         client_socket,
         upstream_socket,
         ws_session,
         session_id,
         tenant_id,
         inbound_id
       ) do
    Logger.debug("[WS #{session_id}] Loop waiting for messages...")

    receive do
      {tag, ^client_socket, data} when tag in [:tcp, :ssl] ->
        handle_ws_client_data(
          client_socket,
          upstream_socket,
          ws_session,
          session_id,
          data,
          tenant_id,
          inbound_id
        )

      {tag, ^upstream_socket, data} when tag in [:tcp, :ssl] ->
        handle_ws_upstream_data(
          client_socket,
          upstream_socket,
          ws_session,
          session_id,
          data,
          tenant_id,
          inbound_id
        )

      {tag, socket} when tag in [:tcp_closed, :ssl_closed] ->
        handle_ws_socket_closed(
          ws_session,
          client_socket,
          socket,
          session_id,
          tenant_id,
          inbound_id
        )

      {tag, socket, reason} when tag in [:tcp_error, :ssl_error] ->
        handle_ws_socket_error(
          ws_session,
          client_socket,
          socket,
          reason,
          session_id,
          tenant_id,
          inbound_id
        )

      :graceful_shutdown ->
        handle_ws_graceful_shutdown(
          ws_session,
          client_socket,
          session_id,
          tenant_id,
          inbound_id
        )

      msg ->
        Logger.warning("[WS #{session_id}] Unexpected message in WebSocket loop: #{inspect(msg)}")

        websocket_loop(
          client_socket,
          upstream_socket,
          ws_session,
          session_id,
          tenant_id,
          inbound_id
        )
    end
  end

  defp handle_ws_client_data(
         client_socket,
         _upstream_socket,
         ws_session,
         session_id,
         data,
         tenant_id,
         inbound_id
       ) do
    receive_time = System.monotonic_time(:microsecond)
    Logger.debug("[WS #{session_id}] Client -> Upstream: #{byte_size(data)} bytes")

    # Decode with client_websocket (per-direction state)
    case Mint.WebSocket.decode(ws_session.client_websocket, data) do
      {:ok, client_websocket, frames} ->
        # Update last activity on WebSocket message
        touch_connection_activity()

        record_ws_frames(frames, session_id, :client_to_server, ws_session, client_socket,
          inbound_id: inbound_id
        )

        actual_upstream = Mint.HTTP.get_socket(ws_session.upstream_conn)

        # With compression: re-encode for upstream. Without: forward raw bytes.
        {upstream_websocket, forward_data} =
          if ws_session.compression_active? do
            encode_frames_for_upstream(ws_session.upstream_websocket, frames)
          else
            {ws_session.upstream_websocket, data}
          end

        send_to_socket(actual_upstream, forward_data)

        # Emit telemetry after forwarding to capture processing latency
        forward_time = System.monotonic_time(:microsecond)

        emit_ws_frame_telemetry(
          frames,
          :client_to_server,
          byte_size(data),
          tenant_id,
          receive_time,
          forward_time
        )

        updated_session = %{
          ws_session
          | client_websocket: client_websocket,
            upstream_websocket: upstream_websocket
        }

        websocket_loop(
          client_socket,
          actual_upstream,
          updated_session,
          session_id,
          tenant_id,
          inbound_id
        )

      {:error, _websocket, reason} ->
        Logger.error("[WS #{session_id}] Error decoding client data: #{inspect(reason)}")
        WebSocketHandler.close_connection(ws_session, 1002, "Protocol Error")
        close_connection(client_socket, inbound_id, :normal)
    end
  end

  defp handle_ws_upstream_data(
         client_socket,
         upstream_socket,
         ws_session,
         session_id,
         data,
         tenant_id,
         inbound_id
       ) do
    receive_time = System.monotonic_time(:microsecond)
    Logger.debug("[WS #{session_id}] Upstream -> Client: #{byte_size(data)} bytes")

    # Decode with upstream_websocket (per-direction state)
    case Mint.WebSocket.decode(ws_session.upstream_websocket, data) do
      {:ok, upstream_websocket, frames} ->
        # Update last activity on WebSocket message
        touch_connection_activity()

        record_ws_frames(frames, session_id, :server_to_client, ws_session, client_socket,
          inbound_id: inbound_id
        )

        # With compression: re-encode for client (server-mode). Without: forward raw bytes.
        {client_websocket, forward_data} =
          if ws_session.compression_active? do
            encode_frames_for_client(ws_session.client_websocket, frames)
          else
            {ws_session.client_websocket, data}
          end

        send_to_socket(client_socket, forward_data)

        # Emit telemetry after forwarding to capture processing latency
        forward_time = System.monotonic_time(:microsecond)

        emit_ws_frame_telemetry(
          frames,
          :server_to_client,
          byte_size(data),
          tenant_id,
          receive_time,
          forward_time
        )

        updated_session = %{
          ws_session
          | upstream_websocket: upstream_websocket,
            client_websocket: client_websocket
        }

        websocket_loop(
          client_socket,
          upstream_socket,
          updated_session,
          session_id,
          tenant_id,
          inbound_id
        )

      {:error, _websocket, reason} ->
        Logger.error("[WS #{session_id}] Error decoding upstream data: #{inspect(reason)}")
        WebSocketHandler.close_connection(ws_session, 1002, "Protocol Error")
        close_connection(client_socket, inbound_id, :normal)
    end
  end

  # Re-encode decoded frames for sending to upstream (proxy-as-client: masked + compressed)
  # Close frames are not compressed (RFC 7692 §8.4), but must still be encoded
  # and forwarded so the upstream receives a clean WebSocket close handshake.
  defp encode_frames_for_upstream(upstream_ws, frames) do
    Enum.reduce(frames, {upstream_ws, []}, fn frame, {ws, acc} ->
      case Mint.WebSocket.encode(ws, frame) do
        {:ok, ws, data} ->
          {ws, [acc, data]}

        {:error, ws, reason} ->
          Logger.error("[WS] Failed to encode frame for upstream: #{inspect(reason)}")
          {ws, acc}
      end
    end)
    |> then(fn {ws, iodata} -> {ws, IO.iodata_to_binary(iodata)} end)
  end

  # Re-encode decoded frames for sending to client (server-mode: unmasked + compressed)
  # Close frames are not compressed (RFC 7692 §8.4), but must still be encoded
  # and forwarded so the client receives a clean WebSocket close handshake.
  defp encode_frames_for_client(client_ws, frames) do
    Enum.reduce(frames, {client_ws, []}, fn frame, {ws, acc} ->
      case WebSocketHandler.server_encode(ws, frame) do
        {:ok, ws, data} ->
          {ws, [acc, data]}

        {:error, ws, reason} ->
          Logger.error("[WS] Failed to encode frame for client: #{inspect(reason)}")
          {ws, acc}
      end
    end)
    |> then(fn {ws, iodata} -> {ws, IO.iodata_to_binary(iodata)} end)
  end

  defp emit_ws_frame_telemetry(frames, direction, bytes, tenant_id, receive_time, forward_time) do
    frame_count = length(frames)

    if frame_count > 0 do
      # Calculate proxy processing latency (time from receive to forward)
      forward_latency = forward_time - receive_time

      :telemetry.execute(
        [:reactive_proxy, :websocket, :message],
        %{count: frame_count, bytes: bytes, forward_latency: forward_latency},
        %{tenant_id: tenant_id, direction: direction}
      )
    end
  end

  defp record_ws_frames(frames, session_id, direction, ws_session, client_socket, opts) do
    Enum.each(frames, fn frame ->
      record_ws_frame(frame, session_id, direction, ws_session, client_socket, opts)
    end)
  end

  defp record_ws_frame(
         {:text, payload},
         session_id,
         direction,
         _ws_session,
         _client_socket,
         _opts
       ) do
    WebSocketRecorder.record_message(session_id, direction, :text, payload)
  end

  defp record_ws_frame(
         {:binary, payload},
         session_id,
         direction,
         _ws_session,
         _client_socket,
         _opts
       ) do
    WebSocketRecorder.record_message(session_id, direction, :binary, payload)
  end

  defp record_ws_frame(
         {:close, code, reason},
         session_id,
         _direction,
         ws_session,
         client_socket,
         opts
       ) do
    Logger.info("[WS #{session_id}] Close frame received: code=#{code}")
    WebSocketHandler.close_connection(ws_session, code, reason)
    inbound_id = Keyword.get(opts, :inbound_id)
    close_connection(client_socket, inbound_id, :normal)
  end

  defp record_ws_frame(
         {:ping, payload},
         session_id,
         direction,
         _ws_session,
         _client_socket,
         _opts
       ) do
    WebSocketRecorder.record_message(session_id, direction, :ping, payload)
  end

  defp record_ws_frame(
         {:pong, payload},
         session_id,
         direction,
         _ws_session,
         _client_socket,
         _opts
       ) do
    WebSocketRecorder.record_message(session_id, direction, :pong, payload)
  end

  defp record_ws_frame(_frame, _session_id, _direction, _ws_session, _client_socket, _opts),
    do: :ok

  defp handle_ws_socket_closed(
         ws_session,
         client_socket,
         socket,
         session_id,
         tenant_id,
         inbound_id
       ) do
    side = if socket == client_socket, do: "client", else: "upstream"
    Logger.info("[WS #{session_id}] WebSocket connection closed by #{side}")

    :telemetry.execute(
      [:reactive_proxy, :websocket, :closed],
      %{count: 1},
      %{tenant_id: tenant_id, side: String.to_atom(side), reason: :normal}
    )

    WebSocketHandler.close_connection(ws_session, 1001, "Connection Closed")
    close_connection(client_socket, inbound_id, :normal)
  end

  defp handle_ws_socket_error(
         ws_session,
         client_socket,
         socket,
         reason,
         session_id,
         tenant_id,
         inbound_id
       ) do
    side = if socket == client_socket, do: "client", else: "upstream"
    Logger.error("[WS #{session_id}] WebSocket error on #{side}: #{inspect(reason)}")

    :telemetry.execute(
      [:reactive_proxy, :websocket, :closed],
      %{count: 1},
      %{tenant_id: tenant_id, side: String.to_atom(side), reason: :error}
    )

    WebSocketHandler.close_connection(ws_session, 1002, "Connection Error")
    close_connection(client_socket, inbound_id, :normal)
  end

  # Triggered when ConnectionTracker.shutdown_all/1 sends :graceful_shutdown to
  # the WebSocket relay loop. Sends a Close(1001 "Going Away") frame to both
  # peers and tears down the connection cleanly.
  defp handle_ws_graceful_shutdown(
         ws_session,
         client_socket,
         session_id,
         tenant_id,
         inbound_id
       ) do
    Logger.info(
      "[proxy-shutdown][WS #{session_id}] graceful shutdown signal received — sending Close(1001) to client and upstream (tenant=#{inspect(tenant_id)})"
    )

    :telemetry.execute(
      [:reactive_proxy, :websocket, :closed],
      %{count: 1},
      %{tenant_id: tenant_id, side: :proxy, reason: :graceful_shutdown}
    )

    WebSocketHandler.close_connection(ws_session, 1001, "Server going away")
    close_connection(client_socket, inbound_id, :normal)
  end

  defp build_websocket_url(request_data, is_ssl \\ false) do
    # Convert HTTP URL to WebSocket URL
    url = build_url(request_data, is_ssl)

    cond do
      String.starts_with?(url, "https://") ->
        String.replace_prefix(url, "https://", "wss://")

      String.starts_with?(url, "http://") ->
        String.replace_prefix(url, "http://", "ws://")

      true ->
        url
    end
  end

  defp extract_port_from_url(url) do
    case URI.parse(url) do
      %URI{port: port} when port != nil -> port
      %URI{scheme: "wss"} -> 443
      %URI{scheme: "ws"} -> 80
      %URI{scheme: "https"} -> 443
      %URI{scheme: "http"} -> 80
      _ -> 80
    end
  end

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

  defp accumulate_inbound_stats(stats, request_data, response) do
    request_body_size = inbound_request_body_size(request_data)
    response_body_size = inbound_response_body_size(response)

    %{
      request_count: (stats[:request_count] || 0) + 1,
      bytes_received: (stats[:bytes_received] || 0) + request_body_size,
      bytes_sent: (stats[:bytes_sent] || 0) + response_body_size
    }
  end

  defp inbound_request_body_size(%{body: body}) when is_binary(body), do: byte_size(body)

  defp inbound_request_body_size(%{body: {:stream, size, _, _, _, _, _, _}})
       when is_integer(size),
       do: size

  defp inbound_request_body_size(%{body: {:stream, size, _, _, _, _}})
       when is_integer(size),
       do: size

  defp inbound_request_body_size(_), do: 0

  defp inbound_response_body_size(%{body: body}) when is_binary(body) and byte_size(body) > 0,
    do: byte_size(body)

  defp inbound_response_body_size(%{body_capture_result: %{size: size}}) when is_integer(size),
    do: size

  defp inbound_response_body_size(%{bytes_received: n}) when is_integer(n), do: n
  defp inbound_response_body_size(%{streamed_bytes: n}) when is_integer(n) and n > 0, do: n
  defp inbound_response_body_size(_), do: 0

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

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  defp build_url(request_data, is_ssl \\ false) do
    build_url_from_uri(request_data.uri, request_data.headers, is_ssl)
  end

  defp build_url_from_uri({:absoluteURI, scheme, host, port, path}, _headers, _is_ssl) do
    port_str = if port == :undefined, do: "", else: ":#{port}"
    "#{scheme}://#{host}#{port_str}#{path}"
  end

  defp build_url_from_uri({:abs_path, path}, headers, is_ssl) do
    host = get_header_value(headers, "Host") || "localhost"
    scheme = if is_ssl, do: "https", else: "http"
    "#{scheme}://#{host}#{path}"
  end

  defp build_url_from_uri({:scheme, host, port}, _headers, _is_ssl) do
    "https://#{host}:#{port}"
  end

  defp build_url_from_uri({_first, host, port}, _headers, _is_ssl) when is_binary(host) do
    "https://#{host}:#{port}"
  end

  defp build_url_from_uri(other, headers, is_ssl) do
    uri_str = to_string(other)

    if String.starts_with?(uri_str, "http") do
      uri_str
    else
      host = get_header_value(headers, "Host") || "localhost"
      scheme = if is_ssl, do: "https", else: "http"
      "#{scheme}://#{host}#{uri_str}"
    end
  end

  defp make_upstream_request(request_data, url, tenant_id, opts) do
    # When a spy test is pending, we need to buffer the response (not stream)
    # so that spy assertion headers can be added before sending to client.
    spy_pending = Map.get(request_data, :spy_test_info) != nil

    client_socket = Keyword.get(opts, :client_socket)
    is_streaming = is_tuple(request_data.body) and elem(request_data.body, 0) == :stream

    headers = prepare_upstream_headers(request_data.headers, request_data.body, is_streaming)
    body = prepare_request_body(request_data.body)
    method = String.downcase(request_data.method)

    # If the request has trailers, wrap the body in a stream function so the
    # upstream pool can send {:eof, trailers} after the body data.
    request_trailers = Map.get(request_data, :request_trailers, [])

    body =
      if request_trailers != [] do
        wrap_body_with_trailers(body, request_trailers)
      else
        body
      end

    request_opts = build_upstream_request_opts(request_data, tenant_id)

    {request_opts, streaming_state} =
      setup_response_streaming(request_opts, client_socket, url, tenant_id, spy_pending)

    execute_upstream_request(method, url, headers, body, request_opts, streaming_state)
  end

  # Wrap a binary body (or existing stream fn) so that it terminates with
  # {:eof, trailers} instead of plain :eof, enabling trailer forwarding upstream.
  defp wrap_body_with_trailers(body, trailers) when is_binary(body) do
    fn ->
      if body == "" do
        {:eof, trailers}
      else
        {:ok, body, fn -> {:eof, trailers} end}
      end
    end
  end

  defp wrap_body_with_trailers(stream_fn, trailers) when is_function(stream_fn, 0) do
    fn -> wrap_stream_fn_result(stream_fn.(), trailers) end
  end

  defp wrap_body_with_trailers(body, _trailers), do: body

  defp wrap_stream_fn_result({:ok, chunk, next_fn}, trailers) do
    {:ok, chunk, fn -> wrap_stream_fn_result(next_fn.(), trailers) end}
  end

  defp wrap_stream_fn_result(:eof, trailers), do: {:eof, trailers}
  defp wrap_stream_fn_result({:eof, existing}, trailers), do: {:eof, existing ++ trailers}
  defp wrap_stream_fn_result({:error, _} = err, _trailers), do: err

  defp prepare_upstream_headers(headers, body, is_streaming) do
    # Headers can be either a map (HTTP/1) or list of tuples (HTTP/2)
    headers = if is_map(headers), do: Map.to_list(headers), else: headers

    # Remove hop-by-hop headers, Transfer-Encoding, Expect, and Content-Length
    headers = filter_hop_by_hop_headers(headers)

    # Add Content-Length header ONLY for buffered bodies
    maybe_add_content_length(headers, body, is_streaming)
  end

  # Headers that should not be forwarded to upstream servers
  @hop_by_hop_headers [
    "connection",
    "proxy-connection",
    "upgrade",
    "te",
    "transfer-encoding",
    "content-length",
    "expect"
  ]

  defp filter_hop_by_hop_headers(headers) do
    # Check if this is an upgrade request (WebSocket or other protocols)
    has_upgrade_header =
      Enum.any?(headers, fn {key, _} ->
        String.downcase(key) == "upgrade"
      end)

    # For upgrade requests, preserve upgrade/connection headers for transparent forwarding
    headers_to_filter =
      if has_upgrade_header do
        # Don't filter upgrade/connection for upgrade requests
        @hop_by_hop_headers -- ["connection", "upgrade"]
      else
        @hop_by_hop_headers
      end

    Enum.reject(headers, fn {key, _value} ->
      lower = String.downcase(key)
      lower in headers_to_filter
    end)
  end

  defp maybe_add_content_length(headers, _body, true), do: headers
  defp maybe_add_content_length(headers, nil, _is_streaming), do: headers
  defp maybe_add_content_length(headers, "", _is_streaming), do: headers

  defp maybe_add_content_length(headers, body, _is_streaming) do
    [{"content-length", Integer.to_string(byte_size(body))} | headers]
  end

  # Handle new 8-element tuple with buffer data
  defp prepare_request_body(
         {:stream, size_or_chunked, socket, collector, result_pid, read_timeout_ms,
          initial_bytes_read, buffer}
       ) do
    Logger.debug(
      "Converting streaming marker to generator (size: #{inspect(size_or_chunked)}, initial_bytes: #{initial_bytes_read})"
    )

    create_body_stream_function(
      socket,
      size_or_chunked,
      collector,
      result_pid,
      read_timeout_ms,
      initial_bytes_read,
      buffer
    )
  end

  # Backwards compatibility for old 6-element tuple
  defp prepare_request_body(
         {:stream, size_or_chunked, socket, collector, result_pid, read_timeout_ms}
       ) do
    Logger.debug("Converting streaming marker to generator (size: #{inspect(size_or_chunked)})")

    create_body_stream_function(
      socket,
      size_or_chunked,
      collector,
      result_pid,
      read_timeout_ms,
      0,
      ""
    )
  end

  defp prepare_request_body(regular_body), do: regular_body

  defp build_upstream_request_opts(request_data, tenant_id) do
    rule_overrides = Map.get(request_data, :rule_overrides, %{})

    # Get per-tenant read timeout from settings cache (not global config)
    # This is the timeout between receiving data chunks, not total request time
    tenant_timeout = ReactiveProxy.Settings.get_pool_config(tenant_id).read_timeout_ms

    [
      tenant_id: tenant_id || "default",
      timeout: rule_overrides[:timeout_ms] || tenant_timeout,
      follow_redirects: false,
      decode_body: false,
      inbound_protocol: Map.get(request_data, :client_protocol, "HTTP/1.1")
    ]
    |> maybe_add_override(:retry_policy, rule_overrides[:retry_policy])
    |> maybe_add_override(:protocol_preference, rule_overrides[:protocol_preference])
  end

  defp setup_response_streaming(opts, nil, _url, _tenant_id, _spy_pending), do: {opts, nil}

  defp setup_response_streaming(opts, client_socket, url, tenant_id, spy_pending) do
    request_host = extract_host_from_url(url)
    record_id = Uniq.UUID.uuid7()
    save_large_payload_domains = get_tenant_large_payload_domains(tenant_id)
    decompression_enabled = ReactiveProxy.Settings.get_enable_response_decompression(tenant_id)

    collector =
      ReactiveProxy.StreamingBodyCollector.start_collection(record_id,
        tenant_id: tenant_id,
        request_host: request_host,
        save_large_payload_domains: save_large_payload_domains,
        decompression_enabled: decompression_enabled
      )

    {:ok, result_pid} = Agent.start_link(fn -> nil end)
    target_pid = self()

    # Generate a unique streaming_request_id to tag messages
    # This prevents messages from failed retry/fallback attempts from being processed
    # when HTTP/2 falls back to HTTP/1.1 or HTTP/1.1 retries on :closed errors
    streaming_request_id = make_ref()

    # Determine socket type for direct writes
    socket_type = get_socket_type(client_socket)

    # Create callback with direct write capability for backpressure
    #
    # For HTTP/1.1 INLINE MODE: The callback runs in the same process as http_proxy_server
    # (because NimblePool transfers connection ownership). In this case, we detect
    # inline mode via `self() == target_pid` and write directly to the socket
    # instead of sending messages to the mailbox (which would pile up while blocked).
    callback =
      create_streaming_callback(
        target_pid,
        streaming_request_id,
        client_socket,
        socket_type,
        collector,
        spy_pending
      )

    streaming_state = %{
      socket: client_socket,
      socket_type: socket_type,
      headers_sent: false,
      bytes_received: 0,
      status: nil,
      response_headers: [],
      collector: collector,
      result_pid: result_pid,
      streaming_request_id: streaming_request_id,
      spy_pending: spy_pending
    }

    {Keyword.put(opts, :response_callback, callback), streaming_state}
  end

  # Determine socket type for direct writes
  defp get_socket_type(socket) when is_port(socket), do: :gen_tcp

  defp get_socket_type(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl

  defp get_socket_type(_socket), do: :ssl

  # Create streaming callback with async write support
  #
  # For HTTP/1.1, the callback runs in http_proxy_server's own process (inline mode).
  # In this case, we write directly to the socket instead of using message passing,
  # providing natural backpressure and immediate TTFB.
  defp create_streaming_callback(
         target_pid,
         streaming_request_id,
         client_socket,
         socket_type,
         collector,
         spy_pending
       ) do
    fn message ->
      # Detect inline mode: if callback runs in target process, we're HTTP/1.1
      # and can write directly to socket instead of piling up messages
      inline_mode = self() == target_pid

      case message do
        {:status, status} ->
          if inline_mode do
            # Store status in inline state for use when headers arrive
            state = get_inline_streaming(streaming_request_id)
            put_inline_streaming(streaming_request_id, %{state | status: status})
          else
            send(target_pid, {:streaming_response, streaming_request_id, {:status, status}})
          end

          :ok

        {:headers, headers} ->
          if inline_mode do
            Logger.debug("[Callback] HTTP/1.1 inline mode - calling handle_inline_headers")

            handle_inline_headers(
              streaming_request_id,
              client_socket,
              socket_type,
              headers,
              collector,
              spy_pending
            )
          else
            Logger.debug(
              "[Callback] HTTP/2 mode - sending headers message to target_pid, content-encoding=#{inspect(get_content_encoding(headers))}"
            )

            send(target_pid, {:streaming_response, streaming_request_id, {:headers, headers}})
          end

          :ok

        {:data, chunk} ->
          if inline_mode do
            # HTTP/1.1 INLINE MODE - write directly to client socket
            handle_inline_data(streaming_request_id, client_socket, socket_type, chunk)
          else
            dispatch_h2_data_chunk(target_pid, streaming_request_id, chunk)
          end

        {:trailers, trailers} ->
          dispatch_trailers(inline_mode, streaming_request_id, target_pid, trailers)
      end
    end
  end

  defp dispatch_trailers(true, streaming_request_id, _target_pid, trailers) do
    state = get_inline_streaming(streaming_request_id)
    put_inline_streaming(streaming_request_id, %{state | trailers: state.trailers ++ trailers})
    :ok
  end

  defp dispatch_trailers(false, streaming_request_id, target_pid, trailers) do
    send(target_pid, {:streaming_response, streaming_request_id, {:trailers, trailers}})
    :ok
  end

  defp dispatch_h2_data_chunk(target_pid, streaming_request_id, chunk) do
    send(target_pid, {:streaming_response, streaming_request_id, {:data, chunk}})
    :ok
  end

  # All HTTP/1.1 inline-mode state lives under a single process-dictionary key
  # {:inline_streaming, streaming_request_id}. The pdict is justified here: the
  # 1-arity response callback is invoked in-process via NimblePool.checkout!
  # with no other channel back to the request flow.
  #
  # phase: :awaiting_headers (only status/trailers may be set)
  #        :streaming        (headers sent to client, data written through)
  #        :buffering        (headers held back, data accumulated in buffer)
  @inline_streaming_initial %{
    phase: :awaiting_headers,
    status: nil,
    socket: nil,
    socket_type: nil,
    collector: nil,
    response_headers: [],
    bytes_written: 0,
    buffer: [],
    trailers: []
  }

  defp get_inline_streaming(streaming_request_id) do
    Process.get({:inline_streaming, streaming_request_id}, @inline_streaming_initial)
  end

  defp put_inline_streaming(streaming_request_id, state) do
    Process.put({:inline_streaming, streaming_request_id}, state)
  end

  # Handle headers in HTTP/1.1 inline mode
  defp handle_inline_headers(
         streaming_request_id,
         socket,
         socket_type,
         headers,
         collector,
         spy_pending
       ) do
    state = get_inline_streaming(streaming_request_id)

    # Use raw status directly, defaulting to 200 only when truly nil
    status = state.status || 200

    # Extract content info for collector
    content_type = get_content_type(headers)
    content_length = get_content_length(headers)
    content_encoding = get_content_encoding(headers)

    # Update collector with content info
    updated_collector =
      collector
      |> Map.put(:content_type, content_type)
      |> Map.put(:expected_size, content_length)
      |> ReactiveProxy.StreamingBodyCollector.set_content_encoding(content_encoding)

    # Decide whether to stream to client immediately
    # When a spy test is pending, force buffer mode so assertion headers
    # can be added before sending headers to the client
    phase =
      if should_stream_response?(headers) and not spy_pending do
        Logger.debug(
          "[HTTP/1.1 Inline] Streaming response (chunked or large), sending headers immediately"
        )

        # Send headers to client NOW - this is the key for low TTFB
        send_streaming_response_headers(socket, status, headers)
        :streaming
      else
        # Buffer mode - don't send headers yet
        :buffering
      end

    put_inline_streaming(streaming_request_id, %{
      state
      | phase: phase,
        status: status,
        socket: socket,
        socket_type: socket_type,
        collector: updated_collector,
        response_headers: headers
    })

    :ok
  end

  # Handle data chunks in HTTP/1.1 inline mode
  defp handle_inline_data(streaming_request_id, socket, socket_type, chunk) do
    case Process.get({:inline_streaming, streaming_request_id}) do
      state when state == nil or state.phase == :awaiting_headers ->
        # Data before headers cannot happen on this path: run_h1_transaction
        # always emits status/headers before any data. Log loudly and drop
        # rather than silently buffering bytes that nothing would drain.
        Logger.error(
          "[HTTP/1.1 Inline] Dropping #{byte_size(chunk)} data bytes received before headers " <>
            "(request_id=#{inspect(streaming_request_id)})"
        )

        :ok

      %{phase: :streaming} = state ->
        # STREAMING MODE: Write directly to client socket (BLOCKING = backpressure!)
        case send_chunked_data_inline(socket, socket_type, chunk) do
          :ok ->
            chunk_size = byte_size(chunk)

            # Update collector for recording
            {updated_collector, _stopped} = update_inline_collector(state.collector, chunk)

            put_inline_streaming(streaming_request_id, %{
              state
              | bytes_written: state.bytes_written + chunk_size,
                collector: updated_collector
            })

            :ok

          {:error, reason} ->
            Logger.error("[HTTP/1.1 Inline] Write failed: #{inspect(reason)}")
            {:error, reason}
        end

      %{phase: :buffering} = state ->
        # BUFFER MODE: Accumulate chunks until response complete
        # Update collector for recording
        {updated_collector, _stopped} = update_inline_collector(state.collector, chunk)

        put_inline_streaming(streaming_request_id, %{
          state
          | buffer: [chunk | state.buffer],
            collector: updated_collector
        })

        :ok
    end
  end

  # Update collector in inline mode, handling stop conditions
  defp update_inline_collector(collector, chunk) do
    case ReactiveProxy.StreamingBodyCollector.add_chunk(collector, chunk) do
      {:ok, updated} ->
        {updated, false}

      {:stop_collecting, _reason, partial} ->
        {partial, true}

      {:error, _reason} ->
        {collector, false}
    end
  end

  # Send chunked data directly (for inline mode)
  # Guard against empty data to prevent premature chunked termination
  defp send_chunked_data_inline(_socket, _socket_type, data) when byte_size(data) == 0, do: :ok

  defp send_chunked_data_inline(socket, socket_type, data) do
    chunk_size = byte_size(data)
    # Format: <size in hex>\r\n<data>\r\n
    chunk = [Integer.to_string(chunk_size, 16), "\r\n", data, "\r\n"]

    case socket_type do
      :ssl -> :ssl.send(socket, chunk)
      :gen_tcp -> :gen_tcp.send(socket, chunk)
    end
  end

  defp execute_upstream_request(method, url, headers, body, opts, streaming_state) do
    Logger.debug("[execute_upstream_request] Called for #{method} #{url}")
    tenant_id = Keyword.get(opts, :tenant_id)

    # Claim a per-tenant StreamBudget slot for the duration of the upstream
    # exchange — this `StreamingHttpAdapter` call site bypassed the cap that
    # `H1PoolForwarder` / `H2HolderCodec` enforce on the other upstream paths,
    # so a tenant could exhaust their H2 budget and then push uncapped traffic
    # through here. Both branches below block until the exchange completes
    # (`execute_realtime_streaming_loop` / the sync path), so `after` releases at
    # the right time. `claim_stream(nil)` is a no-op for tenant-less requests.
    case ReactiveProxy.Proxy.StreamBudget.claim_stream(tenant_id) do
      :ok ->
        try do
          do_execute_upstream_request(method, url, headers, body, opts, streaming_state)
        after
          ReactiveProxy.Proxy.StreamBudget.release_stream(tenant_id)
        end

      {:error, :budget_exhausted} ->
        Logger.warning(
          "[execute_upstream_request] StreamBudget exhausted for tenant=#{inspect(tenant_id)}; " <>
            "refusing upstream request"
        )

        if streaming_state do
          cleanup_inline_state_with_terminator(streaming_state.streaming_request_id)
        end

        {:error, :budget_exhausted}
    end
  end

  defp do_execute_upstream_request(method, url, headers, body, opts, streaming_state) do
    method_atom = HttpMethod.method_to_atom(method)

    # Try async path first for HTTP/2 (enables true streaming)
    # Falls back to sync for HTTP/1.1 or if async setup fails
    # IMPORTANT: Pass response_callback so the pool sends data chunks via
    # {:streaming_response, id, {:data, chunk}} messages to the streaming loop.
    # Without response_callback, data is buffered in response.body which is truncated at 65536 bytes.
    async_result = outbound_adapter().request_async(method_atom, url, headers, body, opts)
    Logger.debug("[execute_upstream_request] request_async returned: #{inspect(async_result)}")

    case async_result do
      {:ok, caller_ref, :http2} ->
        # Async HTTP/2 - process messages in real-time
        case execute_realtime_streaming_loop(streaming_state, caller_ref, opts) do
          {:error, _reason, :headers_sent} = error ->
            # Error after headers were already sent to the client.
            # Cannot retry — would corrupt the HTTP response.
            # Normalize to 2-tuple for upstream callers.
            {:error, elem(error, 1)}

          other_result ->
            other_result
        end

      {:fallback_to_sync, _reason} ->
        # HTTP/1.1 or async not available - use blocking path
        execute_upstream_request_sync(method_atom, url, headers, body, opts, streaming_state)

      {:error, _reason} = error ->
        # Protocol policy rejection (e.g., :protocol_not_allowed, :bridge_not_allowed)
        if streaming_state do
          cleanup_inline_state_with_terminator(streaming_state.streaming_request_id)
        end

        error
    end
  end

  # Sync request path - blocks until response is complete, then drains messages
  defp execute_upstream_request_sync(method_atom, url, headers, body, opts, streaming_state) do
    case outbound_adapter().request(method_atom, url, headers, body, opts) do
      {:ok, %Response{} = response} ->
        final_response = finalize_streaming_response(response, streaming_state)
        retry_count = get_in(final_response.private, [:retry_count]) || 0
        {:ok, {final_response, retry_count}}

      # HTTP/2 to HTTP/1.1 fallback - unwrap the response
      {:http1_fallback_final, {:ok, %Response{} = response}} ->
        final_response = finalize_streaming_response(response, streaming_state)
        retry_count = get_in(final_response.private, [:retry_count]) || 0
        {:ok, {final_response, retry_count}}

      {:http1_fallback_final, {:error, reason}} ->
        if streaming_state do
          cleanup_inline_state_with_terminator(streaming_state.streaming_request_id)
        end

        {:error, reason}

      {:error, reason} ->
        if streaming_state do
          cleanup_inline_state_with_terminator(streaming_state.streaming_request_id)
        end

        {:error, reason}
    end
  end

  # Real-time streaming loop for async HTTP/2 requests
  # Processes messages as they arrive instead of buffering them
  defp execute_realtime_streaming_loop(streaming_state, caller_ref, opts) do
    Logger.debug(
      "[execute_realtime_streaming_loop] Starting for caller_ref=#{inspect(caller_ref)}"
    )

    tenant_id = Keyword.get(opts, :tenant_id, "default")
    timeout = ReactiveProxy.Settings.get_pool_config(tenant_id).read_timeout_ms

    # Upstream death is detected via H2ConnectionHolder.terminate broadcasting
    # :closed, which the drainer converts to {:http2_completion, {:error, ...}}.

    # Initialize loop state - track collector separately so we can update it
    loop_state = %{
      streaming_state: streaming_state,
      collector: streaming_state.collector,
      caller_ref: caller_ref,
      status: nil,
      response_headers: [],
      headers_sent: false,
      bytes_received: 0,
      chunks_count: 0,
      error: nil,
      trailers: []
    }

    do_realtime_streaming_loop(loop_state, timeout)
  end

  # Main real-time streaming receive loop
  defp do_realtime_streaming_loop(loop_state, timeout) do
    %{streaming_state: state, caller_ref: caller_ref} = loop_state
    current_request_id = state.streaming_request_id

    Logger.debug(
      "[do_realtime_streaming_loop] Waiting for messages, current_request_id=#{inspect(current_request_id)}"
    )

    receive do
      {:streaming_response, ^current_request_id, {:status, status}} ->
        # Store status for use when headers arrive
        new_loop_state = %{loop_state | status: status}
        do_realtime_streaming_loop(new_loop_state, timeout)

      {:streaming_response, ^current_request_id, {:headers, headers}} ->
        # Set content_encoding on the collector NOW (before data arrives) so that
        # when DATA chunks come in, they get decompressed correctly for recording.
        # This mirrors what finalize_streaming_response does for the sync path.
        content_encoding = get_content_encoding(headers)

        updated_collector =
          ReactiveProxy.StreamingBodyCollector.set_content_encoding(
            loop_state.collector,
            content_encoding
          )

        # Check if we should stream (chunked or large content-length)
        # When a spy test is pending, force buffer mode so assertion headers
        # can be added before sending headers to the client
        spy_pending = state.spy_pending

        new_loop_state =
          if should_stream_response?(headers) and not loop_state.headers_sent and not spy_pending do
            Logger.debug("[Async Streaming] Streaming response, sending headers immediately")
            status = loop_state.status || 200
            send_streaming_response_headers(state.socket, status, headers)

            %{
              loop_state
              | headers_sent: true,
                response_headers: headers,
                collector: updated_collector
            }
          else
            %{loop_state | response_headers: headers, collector: updated_collector}
          end

        do_realtime_streaming_loop(new_loop_state, timeout)

      {:streaming_response, ^current_request_id, {:data, chunk}} ->
        new_loop_state = handle_streaming_data_chunk(loop_state, chunk)

        # Continue unless we hit an error
        if new_loop_state.error do
          finalize_realtime_streaming(new_loop_state, {:error, new_loop_state.error})
        else
          do_realtime_streaming_loop(new_loop_state, timeout)
        end

      {:streaming_response, ^current_request_id, {:trailers, trailers}} ->
        new_loop_state = %{loop_state | trailers: loop_state.trailers ++ trailers}
        do_realtime_streaming_loop(new_loop_state, timeout)

      {:http2_completion, ^caller_ref, {:ok, response}} ->
        # Request complete - finalize
        finalize_realtime_streaming(loop_state, {:ok, response})

      {:http2_completion, ^caller_ref, {:error, reason}} ->
        # Request failed
        finalize_realtime_streaming(loop_state, {:error, reason})
    after
      timeout ->
        Logger.error(
          "[Async Streaming] Timeout after #{timeout}ms, " <>
            "caller_ref=#{inspect(caller_ref)}, " <>
            "status=#{inspect(loop_state.status)}, " <>
            "headers_sent=#{loop_state.headers_sent}, " <>
            "bytes_received=#{loop_state.bytes_received}"
        )

        finalize_realtime_streaming(loop_state, {:error, :timeout})
    end
  end

  # Handle a data chunk in the streaming loop - either forward to client or buffer
  defp handle_streaming_data_chunk(loop_state, chunk) do
    %{streaming_state: state} = loop_state
    chunk_size = byte_size(chunk)
    new_bytes = loop_state.bytes_received + chunk_size
    new_chunks = loop_state.chunks_count + 1

    if loop_state.headers_sent do
      handle_forwarded_chunk(loop_state, state.socket, chunk, new_bytes, new_chunks)
    else
      handle_buffered_chunk(loop_state, chunk, chunk_size, new_bytes, new_chunks)
    end
  end

  defp handle_forwarded_chunk(loop_state, socket, chunk, new_bytes, new_chunks) do
    case send_chunked_data_safe(socket, chunk) do
      :ok ->
        updated_collector = add_chunk_to_collector(loop_state.collector, chunk)

        %{
          loop_state
          | collector: updated_collector,
            bytes_received: new_bytes,
            chunks_count: new_chunks
        }

      {:error, reason} ->
        Logger.warning("[Async Streaming] Failed to send chunk: #{inspect(reason)}")
        %{loop_state | error: reason, bytes_received: new_bytes, chunks_count: new_chunks}
    end
  end

  defp handle_buffered_chunk(loop_state, chunk, chunk_size, new_bytes, new_chunks) do
    %{streaming_state: state} = loop_state

    case add_chunk_to_collector_with_fallback(loop_state.collector, chunk) do
      {:switch_to_streaming, partial_collector} ->
        Logger.info(
          "[Async Streaming] Collector reached size limit (#{partial_collector.current_size} bytes), switching to streaming mode"
        )

        prev_collector_size = loop_state.collector.current_size
        bytes_contributed = partial_collector.current_size - prev_collector_size
        remaining_size = chunk_size - bytes_contributed

        status = loop_state.status || 200
        send_streaming_response_headers(state.socket, status, loop_state.response_headers)

        {buffered_body_result, updated_collector} = get_collector_body(partial_collector)
        send_buffered_body(state.socket, buffered_body_result)

        if remaining_size > 0 do
          remaining = binary_part(chunk, bytes_contributed, remaining_size)
          send_chunked_data_safe(state.socket, remaining)
        end

        %{
          loop_state
          | headers_sent: true,
            collector: updated_collector,
            bytes_received: new_bytes,
            chunks_count: new_chunks
        }

      {:ok, updated_collector} ->
        %{
          loop_state
          | collector: updated_collector,
            bytes_received: new_bytes,
            chunks_count: new_chunks
        }
    end
  end

  defp send_buffered_body(socket, {:ok, body}) when byte_size(body) > 0 do
    send_chunked_data_safe(socket, body)
  end

  defp send_buffered_body(_socket, {:ok, _empty}), do: :ok

  defp send_buffered_body(_socket, {:error, reason}) do
    Logger.error(
      "[Async Streaming] Failed to retrieve buffered body during streaming switch: #{inspect(reason)}"
    )

    :ok
  end

  # Helper to add chunk to collector, handling stop conditions
  defp add_chunk_to_collector(collector, chunk) do
    case ReactiveProxy.StreamingBodyCollector.add_chunk(collector, chunk) do
      {:ok, updated} -> updated
      {:stop_collecting, _reason, partial} -> partial
    end
  end

  # Helper to add chunk to collector with fallback to streaming when limit reached
  defp add_chunk_to_collector_with_fallback(collector, chunk) do
    case ReactiveProxy.StreamingBodyCollector.add_chunk(collector, chunk) do
      {:ok, updated} ->
        {:ok, updated}

      {:stop_collecting, :inline_threshold_reached, partial} ->
        # Collector hit inline threshold - switch to streaming
        {:switch_to_streaming, partial}

      {:stop_collecting, _other_reason, partial} ->
        # Other stop reasons (like size limit) - keep buffering
        {:ok, partial}
    end
  end

  # Helper to get buffered body from collector
  # Returns {result, updated_collector} where result is {:ok, body} or {:error, reason}
  # The updated_collector has the file handle closed if it was in file storage mode
  defp get_collector_body(collector) do
    case collector.storage_mode do
      :memory when collector.buffer != nil ->
        body = IO.iodata_to_binary(collector.buffer)
        {{:ok, body}, collector}

      :file when is_binary(collector.temp_file_path) ->
        # File storage - need to flush and read the file
        # First, ensure file handle is closed/flushed if open
        closed_collector =
          if is_pid(collector.file_handle) and Process.alive?(collector.file_handle) do
            # Flush delayed_write buffer to disk
            with :ok <- file_datasync(collector.file_handle),
                 :ok <- File.close(collector.file_handle) do
              %{collector | file_handle: nil}
            else
              {:error, reason} ->
                Logger.warning(
                  "[Collector] Failed to close file handle during streaming switch: #{inspect(reason)}"
                )

                # Continue anyway - file might have buffered data we can read
                # Mark handle as nil since we attempted to close it
                %{collector | file_handle: nil}
            end
          else
            collector
          end

        # Read the file contents
        case File.read(closed_collector.temp_file_path) do
          {:ok, content} ->
            Logger.debug(
              "[Collector] Read #{byte_size(content)} bytes from temp file for streaming switch"
            )

            {{:ok, content}, closed_collector}

          {:error, reason} ->
            Logger.error(
              "[Collector] Failed to read temp file #{closed_collector.temp_file_path}: #{inspect(reason)}"
            )

            {{:error, {:file_read_failed, reason}}, closed_collector}
        end

      _ ->
        # No buffer or file - return empty
        {{:ok, ""}, collector}
    end
  end

  # Force delayed_write buffer to flush to disk
  defp file_datasync(file) when is_pid(file) do
    case :file.datasync(file) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Safely send chunked data, returning :ok or {:error, reason}
  defp send_chunked_data_safe(socket, data) do
    case send_chunked_data(socket, data) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # Finalize real-time streaming
  defp finalize_realtime_streaming(loop_state, result) do
    %{streaming_state: state, collector: collector} = loop_state

    case result do
      {:ok, response} ->
        # Send terminator if we were streaming, including any trailers
        if loop_state.headers_sent do
          send_chunked_terminator(state.socket, loop_state.trailers)
        end

        Logger.debug(
          "[Async Streaming] Complete: #{loop_state.bytes_received} bytes in #{loop_state.chunks_count} chunks"
        )

        # CRITICAL: For HTTP/2 async responses, the body is in response.body (not streamed to collector)
        # We need to add it to the collector with proper decompression before finalizing
        content_encoding = get_content_encoding(response.headers)

        updated_collector =
          collector
          |> ReactiveProxy.StreamingBodyCollector.set_content_encoding(content_encoding)
          |> add_body_to_collector_if_present(response.body)

        # Finalize the collector and store result in Agent
        finalize_result = ReactiveProxy.StreamingBodyCollector.finalize(updated_collector)
        Agent.update(state.result_pid, fn _ -> finalize_result end)

        # Build final response
        # CRITICAL: Remove response.body since it's now in the collector (for proper decompression)
        final_response =
          if loop_state.headers_sent do
            # Streaming mode - body already sent to client
            response
            |> Map.put(:body, nil)
            |> Map.put(:streamed_bytes, loop_state.bytes_received)
            |> Map.put(:body_capture_result_pid, state.result_pid)
            |> Map.put(:headers_sent, true)
          else
            # Buffered mode - body is in collector, will be retrieved via body_capture_result_pid
            response
            |> Map.put(:body, nil)
            |> Map.put(:streamed_bytes, loop_state.bytes_received)
            |> Map.put(:body_capture_result_pid, state.result_pid)
            |> Map.put(:headers_sent, false)
          end

        retry_count = get_in(response.private, [:retry_count]) || 0
        {:ok, {final_response, retry_count}}

      {:error, reason} ->
        # Clean up on error
        if loop_state.headers_sent do
          # Try to send terminator even on error
          send_chunked_terminator(state.socket)
        end

        # Finalize collector on error too (no content_encoding update needed for errors)
        finalize_result = ReactiveProxy.StreamingBodyCollector.finalize(collector)
        Agent.update(state.result_pid, fn _ -> finalize_result end)

        # Include headers_sent flag so callers know whether it's safe to retry.
        # Once headers have been written to the client socket, retrying would
        # send a second response on the same connection, corrupting it.
        if loop_state.headers_sent do
          {:error, reason, :headers_sent}
        else
          {:error, reason}
        end
    end
  end

  # Helper to add response body to collector if present (for HTTP/2 async responses)
  defp add_body_to_collector_if_present(collector, nil), do: collector
  defp add_body_to_collector_if_present(collector, ""), do: collector

  defp add_body_to_collector_if_present(collector, body) when is_binary(body) do
    case ReactiveProxy.StreamingBodyCollector.add_chunk(collector, body) do
      {:ok, updated} -> updated
      {:stop_collecting, _reason, partial} -> partial
    end
  end

  defp finalize_streaming_response(response, nil), do: response

  defp finalize_streaming_response(response, streaming_state) do
    Logger.debug(
      "[finalize_streaming_response] Called with response headers: #{inspect(Map.keys(response.headers || %{}))}"
    )

    # Check if HTTP/1.1 inline mode was used (headers processed inline)
    inline_state = Process.get({:inline_streaming, streaming_state.streaming_request_id})
    inline_mode? = inline_state != nil and inline_state.phase != :awaiting_headers
    Logger.debug("[finalize_streaming_response] inline_state present: #{inline_mode?}")

    if inline_mode? do
      # HTTP/1.1 INLINE MODE - data was written directly to socket
      finalize_inline_streaming(response, streaming_state, inline_state)
    else
      # Drop any stray inline state (e.g. status arrived but headers never did)
      cleanup_inline_state(streaming_state.streaming_request_id)

      # HTTP/2 or buffered mode - process messages from mailbox
      # CRITICAL: Update collector with content_encoding from response headers BEFORE processing messages
      # This ensures decompression happens correctly for HTTP/2 responses
      content_encoding = get_content_encoding(response.headers)

      updated_collector =
        ReactiveProxy.StreamingBodyCollector.set_content_encoding(
          streaming_state.collector,
          content_encoding
        )

      updated_streaming_state = %{streaming_state | collector: updated_collector}

      Logger.info(
        "[HTTP/2 Sync] Updated collector with content_encoding=#{inspect(content_encoding)} before processing messages"
      )

      {final_state, chunks_count} = process_streaming_messages(updated_streaming_state, response)

      Logger.debug(
        "Response streaming complete: #{final_state.bytes_received} bytes in #{chunks_count} chunks"
      )

      response_with_body = reconstruct_response_body(response, final_state)

      response_with_body
      |> Map.put(:streamed_bytes, final_state.bytes_received)
      |> Map.put(:body_capture_result_pid, final_state.result_pid)
      |> Map.put(:headers_sent, final_state.headers_sent)
    end
  end

  # Finalize HTTP/1.1 inline streaming
  defp finalize_inline_streaming(response, streaming_state, inline_state) do
    headers_sent = inline_state.phase == :streaming

    # Send chunked terminator if headers were sent (streaming mode), including any trailers
    if headers_sent do
      send_chunked_terminator(inline_state.socket, inline_state.trailers)
    end

    # Calculate total bytes
    total_bytes =
      if headers_sent do
        inline_state.bytes_written
      else
        # Buffer mode - sum up buffered chunks
        Enum.reduce(inline_state.buffer, 0, fn chunk, acc -> acc + byte_size(chunk) end)
      end

    Logger.debug(
      "[HTTP/1.1 Inline] Streaming complete: #{total_bytes} bytes, headers_sent=#{headers_sent}"
    )

    # Update collector with total size and finalize
    updated_collector = %{inline_state.collector | expected_size: total_bytes}
    finalize_and_store_response_body(updated_collector, streaming_state.result_pid)

    # Cleanup process dictionary
    cleanup_inline_state(streaming_state.streaming_request_id)

    # Build final response
    # Use status from inline_state if available (set during header sending)
    final_status = inline_state.status || response.status || 200

    # For buffer mode (headers not sent), reconstruct the body from the raw buffer.
    # The body_capture_result contains redacted content (DataRedactor applied for storage),
    # but we must send the original un-redacted body to the client.
    response =
      if headers_sent do
        response
      else
        body = inline_state.buffer |> Enum.reverse() |> IO.iodata_to_binary()
        Map.put(response, :body, body)
      end

    response
    |> Map.put(:status, final_status)
    |> Map.put(:streamed_bytes, total_bytes)
    |> Map.put(:body_capture_result_pid, streaming_state.result_pid)
    |> Map.put(:headers_sent, headers_sent)
  end

  # Cleanup inline state and send chunked terminator on error
  # This ensures clients receive proper chunked encoding even when streaming fails
  defp cleanup_inline_state_with_terminator(streaming_request_id) do
    inline_state = Process.get({:inline_streaming, streaming_request_id})

    # Send chunked terminator if headers were sent (we're mid-stream)
    if inline_state && inline_state.phase == :streaming do
      try do
        send_chunked_terminator(inline_state.socket)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end

    cleanup_inline_state(streaming_request_id)
  end

  # Cleanup inline state from process dictionary
  # NOTE: The chunked terminator should already have been sent by the caller
  # (e.g., finalize_inline_streaming or cleanup_inline_state_with_terminator).
  # We only clean up process dictionary state here.
  defp cleanup_inline_state(streaming_request_id) do
    Process.delete({:inline_streaming, streaming_request_id})
  end

  defp reconstruct_response_body(response, %{headers_sent: true}), do: response

  # For non-streaming responses, do NOT set body from storage_result here.
  # Leave body as nil so retrieve_body_from_capture will be called later,
  # which properly handles recompression for decompressed bodies.
  defp reconstruct_response_body(response, %{result_pid: _result_pid}), do: response

  # Process streaming response messages
  defp process_streaming_messages(state, response) do
    process_streaming_loop(state, response, 0)
  end

  defp process_streaming_loop(state, response, chunks_count) do
    # Get the streaming_request_id to filter messages from stale retry/fallback attempts
    current_request_id = state.streaming_request_id

    receive do
      {:streaming_response, ^current_request_id, {:headers, headers}} ->
        Logger.debug("[HTTP/2 Headers] Received response headers via streaming callback")

        # Extract content-type, content-length, and content-encoding from headers for collector
        content_type = get_content_type(headers)
        content_length = get_content_length(headers)
        content_encoding = get_content_encoding(headers)

        Logger.info(
          "[HTTP/2 Headers] content_encoding=#{inspect(content_encoding)}, about to call set_content_encoding"
        )

        # Update collector with content-type, expected size, and content-encoding for decompression
        updated_collector =
          state.collector
          |> Map.put(:content_type, content_type)
          |> Map.put(:expected_size, content_length)
          |> ReactiveProxy.StreamingBodyCollector.set_content_encoding(content_encoding)

        # Send status line and headers with chunked encoding if this is a large/chunked response
        new_state =
          if should_stream_response?(headers) do
            Logger.info(
              "Streaming response (chunked or large), sending headers with Transfer-Encoding: chunked"
            )

            send_streaming_response_headers(state.socket, response.status, headers)

            %{
              state
              | headers_sent: true,
                response_headers: headers,
                collector: updated_collector
            }
          else
            %{state | response_headers: headers, collector: updated_collector}
          end

        process_streaming_loop(new_state, response, chunks_count)

      {:streaming_response, ^current_request_id, {:data, chunk}} ->
        # Add chunk to collector for body capture
        updated_collector =
          case ReactiveProxy.StreamingBodyCollector.add_chunk(state.collector, chunk) do
            {:ok, updated_collector} ->
              updated_collector

            {:stop_collecting, reason, partial_collector} ->
              Logger.info(
                "[RESPONSE STREAMING] Stopped collecting response body: #{inspect(reason)}"
              )

              partial_collector

            {:error, reason} ->
              Logger.error(
                "[RESPONSE STREAMING] Error adding chunk to collector: #{inspect(reason)}"
              )

              state.collector
          end

        # Stream chunk to client if headers were sent (streaming mode)
        new_state =
          if state.headers_sent do
            send_chunked_data(state.socket, chunk)

            %{
              state
              | bytes_received: state.bytes_received + byte_size(chunk),
                collector: updated_collector
            }
          else
            # Buffering mode - chunks will be in response.body
            %{
              state
              | bytes_received: state.bytes_received + byte_size(chunk),
                collector: updated_collector
            }
          end

        process_streaming_loop(new_state, response, chunks_count + 1)

      {:streaming_response, ^current_request_id, {:trailers, trailers}} ->
        new_state = %{state | trailers: state.trailers ++ trailers}
        process_streaming_loop(new_state, response, chunks_count)

      {:streaming_response, _stale_request_id, _message} ->
        # Discard messages from stale retry/fallback attempts
        # This prevents the body size doubling bug when HTTP/2 falls back to HTTP/1.1
        # or when HTTP/1.1 retries on :closed errors
        process_streaming_loop(state, response, chunks_count)
    after
      0 ->
        # No more messages in mailbox, streaming complete
        if state.headers_sent do
          # Send final chunk to signal end, including any trailers
          send_chunked_terminator(state.socket, state.trailers)
        end

        # Update collector's expected_size with total bytes received
        # This ensures we record the actual response size, not just what we captured
        updated_collector = %{state.collector | expected_size: state.bytes_received}

        # Finalize collector and store result in Agent
        finalize_and_store_response_body(updated_collector, state.result_pid)

        {state, chunks_count}
    end
  end

  # Finalize response body collector and store result in Agent
  defp finalize_and_store_response_body(collector, result_pid) do
    case ReactiveProxy.StreamingBodyCollector.finalize(collector) do
      {:ok, storage_result} ->
        # Store result in Agent for later retrieval by HttpExchangeRecorder
        Agent.update(result_pid, fn _ -> storage_result end)

      {:error, reason} ->
        Logger.error("[RESPONSE STREAMING] Failed to finalize collector: #{inspect(reason)}")

        # Still record body size even when file storage fails (e.g., :eacces permission error)
        # The collector tracks original_size (wire bytes) regardless of storage success
        fallback_size =
          if is_integer(collector.expected_size) and collector.expected_size > 0 do
            collector.expected_size
          else
            collector.original_size
          end

        fallback_result = %{
          storage_type: nil,
          content: nil,
          file_path: nil,
          content_type: collector.content_type,
          size: fallback_size,
          is_truncated: false,
          was_decompressed: collector.was_decompressed == true,
          content_encoding: collector.content_encoding
        }

        Agent.update(result_pid, fn _ -> fallback_result end)
    end
  end

  # Send response headers with Transfer-Encoding: chunked
  defp send_streaming_response_headers(socket, status, headers) do
    # Send status line
    status_line = "HTTP/1.1 #{status} #{get_status_text(status)}\r\n"
    send_to_socket(socket, status_line)

    # Filter headers and add Transfer-Encoding: chunked
    filtered_headers =
      headers
      |> Enum.reject(fn {key, _values} ->
        # Remove headers we'll set ourselves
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
    Enum.each(filtered_headers, fn {key, values} ->
      Enum.each(List.wrap(values), fn value ->
        header_line = "#{key}: #{value}\r\n"
        send_to_socket(socket, header_line)
      end)
    end)

    # Add Transfer-Encoding: chunked
    send_to_socket(socket, "Transfer-Encoding: chunked\r\n")

    # Status 101 means protocol switch - connection cannot be reused for HTTP
    connection_header =
      if status == 101, do: "Connection: close\r\n", else: "Connection: keep-alive\r\n"

    send_to_socket(socket, connection_header)

    # End headers
    send_to_socket(socket, "\r\n")
  end

  # Send a data chunk in chunked transfer encoding format
  # Guard against empty data: a 0-byte chunk would send "0\r\n\r\n" which is the
  # chunked encoding terminator, prematurely ending the response and corrupting
  # keep-alive connections.
  defp send_chunked_data(_socket, data) when byte_size(data) == 0, do: :ok

  defp send_chunked_data(socket, data) do
    chunk_size = byte_size(data)

    # Format: <size in hex>\r\n<data>\r\n
    # Use iolist to avoid copying data into a single binary
    chunk = [Integer.to_string(chunk_size, 16), "\r\n", data, "\r\n"]
    send_to_socket(socket, chunk)
  end

  # Strip bare CR/LF from trailer names or values to prevent CRLF injection
  # into the HTTP/1.1 wire format (malicious upstreams could inject headers).
  defp sanitize_trailer_field(value) do
    value |> to_string() |> String.replace(~r/[\r\n]/, "")
  end

  # Send final 0-size chunk to signal end of chunked response.
  # If trailers are present, format is: 0\r\n<name: value\r\n>...\r\n
  defp send_chunked_terminator(socket, trailers \\ []) do
    if trailers == [] do
      send_to_socket(socket, "0\r\n\r\n")
    else
      trailer_lines =
        Enum.map(trailers, fn {k, v} ->
          "#{sanitize_trailer_field(k)}: #{sanitize_trailer_field(v)}\r\n"
        end)

      send_to_socket(socket, ["0\r\n" | trailer_lines] ++ ["\r\n"])
    end
  end

  defp send_response_to_client(socket, %Response{} = response) do
    Logger.debug("[send_response_to_client] Called with status=#{response.status}")

    # Send status line
    status_line = "HTTP/1.1 #{response.status} #{get_status_text(response.status)}\r\n"
    send_to_socket(socket, status_line)

    trailers = response.trailers || []
    {body_binary, stream_file_path} = prepare_response_body(response.body)
    upstream_content_length = extract_upstream_content_length(response.headers)

    send_filtered_response_headers(socket, response.headers)

    # Status 101 means protocol switch - connection cannot be reused for HTTP
    connection_header =
      if response.status == 101, do: "Connection: close\r\n", else: "Connection: keep-alive\r\n"

    if trailers != [] and stream_file_path == nil do
      send_response_body_with_trailers(socket, body_binary, connection_header, trailers)
    else
      send_response_body(
        socket,
        body_binary,
        stream_file_path,
        upstream_content_length,
        connection_header
      )
    end
  end

  defp prepare_response_body(nil), do: {"", nil}
  defp prepare_response_body(""), do: {"", nil}
  defp prepare_response_body({:stream_file, file_path, _size}), do: {"", file_path}
  defp prepare_response_body(binary) when is_binary(binary), do: {binary, nil}
  defp prepare_response_body(other), do: {Jason.encode!(other), nil}

  defp extract_upstream_content_length(headers) do
    case Map.get(headers, "content-length") do
      [value | _] -> value
      _ -> nil
    end
  end

  @hop_by_hop_headers ~w(transfer-encoding content-length connection keep-alive
    proxy-authenticate proxy-authorization trailer upgrade proxy-connection)

  defp send_filtered_response_headers(socket, headers) do
    headers
    |> Enum.reject(fn {key, _values} -> String.downcase(key) in @hop_by_hop_headers end)
    |> Enum.each(fn {key, values} when is_list(values) ->
      Enum.each(values, fn value ->
        send_to_socket(socket, "#{key}: #{value}\r\n")
      end)
    end)
  end

  defp send_response_body(socket, _body_binary, stream_file_path, _upstream_cl, connection_header)
       when is_binary(stream_file_path) do
    send_to_socket(socket, "Transfer-Encoding: chunked\r\n")
    send_to_socket(socket, connection_header)
    send_to_socket(socket, "\r\n")
    stream_file_chunked(socket, stream_file_path, &send_to_socket/2)
  end

  defp send_response_body(socket, body_binary, nil, upstream_content_length, connection_header) do
    content_length =
      if body_binary == "" && upstream_content_length do
        upstream_content_length
      else
        Integer.to_string(byte_size(body_binary))
      end

    send_to_socket(socket, "Content-Length: #{content_length}\r\n")
    send_to_socket(socket, connection_header)
    send_to_socket(socket, "\r\n")

    if body_binary != "" do
      send_to_socket(socket, body_binary)
    end
  end

  # Send response body using chunked encoding with trailing headers.
  # Format: Transfer-Encoding: chunked + Trailer header, body as single chunk, trailers after 0-chunk.
  defp send_response_body_with_trailers(socket, body_binary, connection_header, trailers) do
    trailer_names = Enum.map_join(trailers, ", ", fn {k, _v} -> sanitize_trailer_field(k) end)
    send_to_socket(socket, "Transfer-Encoding: chunked\r\n")
    send_to_socket(socket, "Trailer: #{trailer_names}\r\n")
    send_to_socket(socket, connection_header)
    send_to_socket(socket, "\r\n")

    if body_binary != "" do
      chunk_size = byte_size(body_binary)
      send_to_socket(socket, [Integer.to_string(chunk_size, 16), "\r\n", body_binary, "\r\n"])
    end

    # Terminator chunk
    send_to_socket(socket, "0\r\n")

    # Trailing headers
    Enum.each(trailers, fn {k, v} ->
      send_to_socket(socket, "#{sanitize_trailer_field(k)}: #{sanitize_trailer_field(v)}\r\n")
    end)

    # Final blank line
    send_to_socket(socket, "\r\n")
  end

  # Stream file to client using HTTP chunked transfer encoding
  # Used for large mock response bodies stored on disk
  # Format: <size in hex>\r\n<data>\r\n ... 0\r\n\r\n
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

  # Helper to determine if a response should be streamed
  defp should_stream_response?(headers) do
    # Check for Transfer-Encoding: chunked
    chunked? =
      Enum.any?(headers, fn {key, values} ->
        String.downcase(key) == "transfer-encoding" &&
          Enum.any?(List.wrap(values), fn v -> String.downcase(v) =~ "chunked" end)
      end)

    # Check for large Content-Length (>= streaming threshold)
    # This matches the configured inline threshold to ensure
    # responses larger than what we can store inline are streamed to the client
    large_content? =
      Enum.any?(headers, fn {key, values} ->
        if String.downcase(key) == "content-length" do
          case List.wrap(values) do
            [value | _] ->
              case Integer.parse(value) do
                # Compare against configured streaming threshold
                {size, _} -> size >= streaming_threshold()
                :error -> false
              end

            _ ->
              false
          end
        else
          false
        end
      end)

    chunked? || large_content?
  end

  # Legacy function for backward compatibility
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

  defp make_upstream_https_request(request_data, host, port, tenant_id, opts) do
    # Build the full URL for the upstream request - handle URI tuple properly
    path =
      case request_data.uri do
        {:abs_path, path} ->
          path

        {:absoluteURI, _scheme, _host, _port, path} ->
          path

        uri when is_binary(uri) ->
          # If it's a binary string, check if it starts with /
          if String.starts_with?(uri, "/"), do: uri, else: "/" <> uri

        other ->
          Logger.warning("Unexpected URI format: #{inspect(other)}")
          "/" <> to_string(other)
      end

    url = "https://#{host}:#{port}#{path}"

    Logger.debug(
      "Making upstream HTTPS request to: #{url} (URI was: #{inspect(request_data.uri)})"
    )

    # Use our existing make_upstream_request function, passing through client_socket if provided
    make_upstream_request(request_data, url, tenant_id, opts)
  end

  defp build_url_from_request(request_data, host, port) do
    # Handle URI tuple properly for URL building
    path =
      case request_data.uri do
        {:abs_path, path} -> path
        {:absoluteURI, _scheme, _host, _port, path} -> path
        uri when is_binary(uri) -> uri
        other -> to_string(other)
      end

    "https://#{host}:#{port}#{path}"
  end

  # Adds spy test result headers to the response
  defp add_assertion_result_headers(%Response{} = response, assertion_result) do
    # test-id is the test definition UUID; definition-id kept as alias
    base_headers = %{
      "reactive-proxy-test-executed" => ["true"],
      "reactive-proxy-test-type" => ["spy"],
      "reactive-proxy-test-id" => [to_string(assertion_result.test_id)],
      "reactive-proxy-test-definition-id" => [to_string(assertion_result.test_id)],
      "reactive-proxy-test-result" => [to_string(assertion_result.status)]
    }

    # Add failure reasons if there are any
    headers_with_failures =
      if assertion_result.status == :failure && assertion_result.assertion_results do
        # Extract failure reasons from all failed assertions
        # NOTE: assertion_results uses ATOM keys, not string keys
        failure_reasons =
          assertion_result.assertion_results
          |> Map.get(:assertions, [])
          |> Enum.filter(fn assertion -> !Map.get(assertion, :passed) end)
          |> Enum.map(fn assertion -> Map.get(assertion, :reason) end)
          |> Enum.reject(&is_nil/1)
          |> Enum.join("; ")

        if failure_reasons != "" do
          Map.put(base_headers, "reactive-proxy-test-failure-reason", [failure_reasons])
        else
          base_headers
        end
      else
        base_headers
      end

    # Add seq header if present in the original request
    headers_with_seq =
      if assertion_result[:test_seq] do
        Map.put(headers_with_failures, "reactive-proxy-test-seq", [assertion_result.test_seq])
      else
        headers_with_failures
      end

    new_headers = Map.merge(response.headers, headers_with_seq)
    %{response | headers: new_headers}
  end

  defdelegate get_header_case_insensitive(headers, name),
    to: ReactiveProxy.Proxy.HeaderUtils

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

  defp extract_host_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when not is_nil(host) ->
        # Include port if non-standard
        if port && port != 80 && port != 443 do
          "#{host}:#{port}"
        else
          host
        end

      _ ->
        nil
    end
  end

  defp extract_host_from_url(_), do: nil

  # Helper functions for redirect tracking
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

  # Determine appropriate HTTP status code based on error type
  # Client errors (4xx)
  defp determine_error_status(%HTTPError{reason: {:invalid_request_target, _}}),
    do: {400, "Bad Request"}

  defp determine_error_status(%HTTPError{reason: {:request_uri_too_long, _}}),
    do: {414, "URI Too Long"}

  defp determine_error_status(%HTTPError{reason: {:header_too_large, _}}),
    do: {431, "Request Header Fields Too Large"}

  defp determine_error_status(%HTTPError{reason: {:invalid_header, _}}),
    do: {400, "Bad Request"}

  defp determine_error_status({:error, :body_too_large}), do: {413, "Payload Too Large"}

  # Protocol restriction errors
  defp determine_error_status(:protocol_not_allowed),
    do: {403, "Outbound protocol not allowed for this tenant"}

  defp determine_error_status(:bridge_not_allowed),
    do: {403, "Protocol bridge not allowed for this tenant"}

  # Timeout errors
  defp determine_error_status(%ReactiveProxy.Proxy.TransportError{reason: :timeout}) do
    {504,
     "Gateway Timeout - Upstream server did not respond within #{get_outbound_timeout(:read_timeout_ms, 600_000)}ms"}
  end

  defp determine_error_status(:timeout), do: {504, "Gateway Timeout"}
  defp determine_error_status(:pool_timeout), do: {504, "Gateway Timeout"}

  # Connection errors - all 502s
  defp determine_error_status(%ReactiveProxy.Proxy.TransportError{reason: reason})
       when reason in [:econnrefused, :nxdomain, :ehostunreach, :closed, :enotconn],
       do: {502, "Bad Gateway"}

  defp determine_error_status(reason)
       when reason in [
              :connection_refused,
              :dns_resolution_failed,
              :no_route_to_host,
              :ssl_handshake_failed
            ],
       do: {502, "Bad Gateway"}

  # Storage errors
  defp determine_error_status({:error, :storage_failed}), do: {507, "Insufficient Storage"}

  # Default to 502 for unknown errors
  defp determine_error_status(_), do: {502, "Bad Gateway"}

  # Error formatting helpers - specific structs first, then atoms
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

  # Record upstream certificate verification errors
  defp maybe_record_upstream_certificate_error(error_reason, request_data, prepared_request) do
    Logger.info(
      "[SSL Error] maybe_record_upstream_certificate_error CALLED with error: #{inspect(error_reason)}"
    )

    case extract_certificate_error(error_reason) do
      {:ok, {error_type, error_message}} ->
        {host, port} = extract_host_and_port(request_data, prepared_request)
        tenant_id = extract_tenant_id_for_cert_error(request_data, prepared_request)
        inbound_conn_id = extract_inbound_connection_id(request_data, prepared_request)

        if tenant_id && host != "unknown" do
          record_certificate_error(
            tenant_id,
            host,
            port,
            error_type,
            error_message,
            inbound_conn_id
          )
        else
          Logger.warning("[SSL Error] Skipping - tenant_id: #{inspect(tenant_id)}, host: #{host}")
          :skip
        end

      :not_certificate_error ->
        Logger.debug("[SSL Error Debug] Not a certificate error, skipping")
        :skip
    end
  end

  defp extract_host_and_port(request_data, prepared_request) do
    cond do
      prepared_request && Map.has_key?(prepared_request, :url) ->
        uri = URI.parse(prepared_request.url)
        {uri.host || "unknown", uri.port || 443}

      request_data && Map.has_key?(request_data, :headers) ->
        extract_host_from_headers(request_data.headers)

      true ->
        {"unknown", 443}
    end
  end

  defp extract_host_from_headers(headers) do
    host_header = Map.get(headers, "Host") || Map.get(headers, "host")

    if host_header do
      case String.split(host_header, ":") do
        [h, p] -> {h, safe_parse_port(p)}
        [h] -> {h, 443}
      end
    else
      {"unknown", 443}
    end
  end

  defp extract_inbound_connection_id(request_data, prepared_request) do
    cond do
      prepared_request && Map.has_key?(prepared_request, :inbound_connection_id) ->
        prepared_request.inbound_connection_id

      request_data && Map.has_key?(request_data, :auth_info) ->
        get_in(request_data, [:auth_info, :inbound_connection_id])

      true ->
        nil
    end
  end

  defp extract_tenant_id_for_cert_error(request_data, prepared_request) do
    cond do
      prepared_request && Map.has_key?(prepared_request, :tenant_id) ->
        prepared_request.tenant_id

      request_data && Map.has_key?(request_data, :auth_info) ->
        get_in(request_data, [:auth_info, :tenant_id])

      true ->
        nil
    end
  end

  defp record_certificate_error(
         tenant_id,
         host,
         port,
         error_type,
         error_message,
         inbound_connection_id
       ) do
    attrs = %{
      tenant_id: tenant_id,
      host: host,
      port: port,
      error_direction: :upstream,
      error_type: error_type,
      error_message: error_message,
      inbound_connection_id: inbound_connection_id,
      occurred_at: DateTime.utc_now()
    }

    case CertificateErrorRecorder.create(attrs) do
      {:ok, error_id} ->
        Logger.info(
          "[SSL Error] Recorded upstream certificate error for #{host}:#{port} - #{error_type}"
        )

        error_map = CertificateErrorRecorder.build_error_map(attrs, error_id)
        broadcast_certificate_error(tenant_id, error_map)
        :ok

      {:error, error} ->
        Logger.error("[SSL Error] Failed to record upstream error: #{inspect(error)}")
        :error
    end
  end

  defp broadcast_certificate_error(tenant_id, error_record) do
    tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = ReactiveProxy.StreamTypes.certificate_errors(tenant_id_str)

    ReactiveProxy.StreamBuffer.add_message(
      stream_type,
      {:certificate_error_created, error_record},
      %{tenant_id: tenant_id_str}
    )
  end

  # Extract certificate error details from various error formats
  defp extract_certificate_error(error_reason) do
    case error_reason do
      # TransportError with connection_failed and Mint.TransportError
      %ReactiveProxy.Proxy.TransportError{
        reason: {:connection_failed, %Mint.TransportError{reason: reason}}
      } ->
        Logger.debug(
          "[SSL Error Debug] Matched ReactiveProxy.Proxy.TransportError with connection_failed pattern"
        )

        extract_mint_certificate_error(reason)

      # Direct Mint.TransportError
      %Mint.TransportError{reason: reason} ->
        Logger.debug("[SSL Error Debug] Matched direct Mint.TransportError pattern")
        extract_mint_certificate_error(reason)

      # Nested error tuple
      {:connection_failed, %Mint.TransportError{reason: reason}} ->
        Logger.debug("[SSL Error Debug] Matched nested error tuple pattern")
        extract_mint_certificate_error(reason)

      # TLS alert directly
      {:tls_alert, alert} ->
        Logger.debug("[SSL Error Debug] Matched direct TLS alert pattern: #{inspect(alert)}")
        classify_tls_alert(alert)

      _ ->
        Logger.debug("[SSL Error Debug] No pattern matched in extract_certificate_error")
        :not_certificate_error
    end
  end

  # Extract certificate error from Mint error reason
  defp extract_mint_certificate_error(reason) do
    Logger.debug(
      "[SSL Error Debug] extract_mint_certificate_error called with: #{inspect(reason)}"
    )

    case reason do
      {:tls_alert, alert} ->
        Logger.debug("[SSL Error Debug] Found TLS alert in Mint error: #{inspect(alert)}")
        classify_tls_alert(alert)

      _ ->
        Logger.debug("[SSL Error Debug] Mint error is not a TLS alert")
        :not_certificate_error
    end
  end

  # Classify TLS alert into certificate error type
  defp classify_tls_alert(alert) do
    Logger.debug("[SSL Error Debug] classify_tls_alert called with: #{inspect(alert)}")
    do_classify_tls_alert(alert)
  end

  defp do_classify_tls_alert({:handshake_failure, message})
       when is_list(message) or is_binary(message) do
    message_str = to_string(message)
    Logger.debug("[SSL Error Debug] Handshake failure message: #{message_str}")
    classify_handshake_failure(message_str)
  end

  defp do_classify_tls_alert({:unknown_ca, _}) do
    {:ok, {:unknown_ca, "Certificate signed by unknown authority"}}
  end

  defp do_classify_tls_alert({:bad_certificate, _}) do
    {:ok, {:unknown, "Bad certificate"}}
  end

  defp do_classify_tls_alert({:certificate_expired, _}) do
    {:ok, {:expired, "Certificate has expired"}}
  end

  defp do_classify_tls_alert({:certificate_revoked, _}) do
    {:ok, {:revoked, "Certificate has been revoked"}}
  end

  defp do_classify_tls_alert(_other), do: :not_certificate_error

  @handshake_failure_patterns [
    {"selfsigned_peer", {:self_signed, "Self-signed certificate rejected"}},
    {"unknown_ca", {:unknown_ca, "Certificate signed by unknown authority"}},
    {"certificate_expired", {:expired, "Certificate has expired"}},
    {"hostname_mismatch", {:hostname_mismatch, "Certificate hostname does not match"}}
  ]

  defp classify_handshake_failure(message_str) do
    case find_handshake_pattern(message_str) do
      {:ok, result} ->
        if elem(result, 0) == :self_signed do
          Logger.debug("[SSL Error Debug] Matched selfsigned_peer")
        end

        {:ok, result}

      :not_found ->
        {:ok, {:unknown, "SSL handshake failed: handshake_failure"}}
    end
  end

  defp find_handshake_pattern(message_str) do
    Enum.find_value(@handshake_failure_patterns, :not_found, fn {pattern, result} ->
      if String.contains?(message_str, pattern), do: {:ok, result}
    end)
  end

  # Helper to format specific connection failure reasons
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

  defp record_passthrough_stats(tenant_id, prepared_request, response, response_time_us, reason) do
    # Handle both full structure (from broadcast_request) and minimal structure
    # In minimal structure: %{request_data: ..., url: ..., user_id: ...}
    # In full structure: method/headers/body at top level
    {method, headers, body} =
      case prepared_request do
        %{request_data: request_data} ->
          # Minimal structure - extract from request_data
          {
            Map.get(request_data, :method, "GET"),
            Map.get(request_data, :headers, %{}),
            Map.get(request_data, :body, "")
          }

        _ ->
          # Full structure - access directly
          {
            Map.get(prepared_request, :method, "GET"),
            Map.get(prepared_request, :headers, %{}),
            Map.get(prepared_request, :body, "")
          }
      end

    # Extract host from URL
    host =
      case URI.parse(prepared_request.url) do
        %URI{host: host} when is_binary(host) -> host
        _ -> "unknown"
      end

    # Calculate bytes - ensure all values are binaries for byte_size/1
    response_body = to_binary(Map.get(response, :body, ""))
    body_bin = to_binary(body || "")
    url = to_binary(prepared_request.url || "")

    bytes_sent =
      byte_size(method <> " " <> url <> " HTTP/1.1\r\n") +
        estimate_headers_size(headers) +
        byte_size(body_bin)

    bytes_received =
      byte_size("HTTP/1.1 #{response.status}\r\n") +
        estimate_headers_size(response.headers) +
        byte_size(response_body)

    # Record to passthrough stats
    PassthroughStatsCollector.record_passthrough_request(
      tenant_id,
      %{
        type: :http_passthrough,
        host: host,
        status_code: response.status,
        bytes_sent: bytes_sent,
        bytes_received: bytes_received,
        response_time_us: response_time_us,
        request_count: 1,
        reason: reason
      }
    )
  rescue
    error ->
      Logger.error("[HttpProxyServer] Failed to record passthrough stats: #{inspect(error)}")
  end

  defp estimate_headers_size(headers) when is_map(headers) do
    headers
    |> Enum.reduce(0, fn {key, value}, acc ->
      # Each header is "Key: Value\r\n"
      acc + byte_size(to_string(key)) + 2 + byte_size(to_string(value)) + 2
    end)
    # Add final \r\n
    |> Kernel.+(2)
  end

  defp estimate_headers_size(_), do: 2

  defp to_binary(val) when is_binary(val), do: val
  defp to_binary(val) when is_list(val), do: IO.iodata_to_binary(val)
  defp to_binary(nil), do: ""
  # Streaming body tuples {:stream, :chunked, ...} cannot be converted to string
  defp to_binary({:stream, _, _}), do: ""

  defp to_binary(val) when is_tuple(val) do
    Logger.warning(
      "to_binary: unexpected tuple value, returning empty string: #{inspect(val, limit: 5)}"
    )

    ""
  end

  defp to_binary(val), do: to_string(val)

  # Redirect loop detection using ETS for tracking
  defp check_redirect_loop(request_data, host, location) do
    # Create a unique key for this request chain
    request_key =
      {request_data.client_ip, request_data.method, extract_path_from_uri(request_data.uri)}

    # Get or create redirect chain tracking table
    table_name = :redirect_chains
    ensure_redirect_table_exists(table_name)

    # Get current chain
    chain =
      case :ets.lookup(table_name, request_key) do
        [{^request_key, existing_chain}] -> existing_chain
        [] -> []
      end

    # Add current redirect to chain
    new_entry = {host, location, System.system_time(:second)}
    updated_chain = [new_entry | chain]

    # Check for loops
    if detect_loop_in_chain(updated_chain) do
      Logger.warning(
        "⚠️  REDIRECT LOOP DETECTED for #{host}! Chain: #{inspect(Enum.reverse(updated_chain))}"
      )

      # Clean up the chain since we detected a loop
      :ets.delete(table_name, request_key)
    else
      # Store updated chain with TTL (5 minutes)
      :ets.insert(table_name, {request_key, updated_chain})

      # Schedule cleanup
      Process.send_after(self(), {:cleanup_redirect_chain, table_name, request_key}, 300_000)

      # Warn if chain is getting long
      if length(updated_chain) > 5 do
        Logger.warning("⚠️  Long redirect chain (#{length(updated_chain)} redirects) for #{host}")
      end
    end
  end

  defp ensure_redirect_table_exists(table_name) do
    case :ets.whereis(table_name) do
      :undefined ->
        :ets.new(table_name, [:named_table, :public, :set])

      _ ->
        :ok
    end
  end

  defp extract_path_from_uri({:abs_path, path}) do
    # Split off query string if present
    case String.split(path, "?", parts: 2) do
      [path_only, _query] -> path_only
      [path_only] -> path_only
    end
  end

  defp extract_path_from_uri({:absoluteURI, _, _, _, path}), do: path

  defp extract_path_from_uri(uri) when is_binary(uri) do
    # Handle string URIs (from HTTP proxy requests)
    case URI.parse(uri) do
      %URI{path: path} when is_binary(path) and path != "" -> path
      _ -> "/"
    end
  end

  defp extract_path_from_uri(_), do: "/"

  defp detect_loop_in_chain(chain) when length(chain) < 2, do: false

  defp detect_loop_in_chain(chain) do
    # Check if any location appears multiple times in the chain
    locations = Enum.map(chain, fn {_host, location, _time} -> location end)

    # If we see the same location twice, it's likely a loop
    length(locations) != length(Enum.uniq(locations))
  end

  # Routing Rules Integration

  # Helper to check if exchange recording is enabled based on compiler options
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

  defp apply_routing_rules(request_data, url, tenant_id) do
    # Prepare request for routing engine
    scheme = if(String.starts_with?(url, "https://"), do: "https", else: "http")

    # Build request with scheme first so port extraction can use it
    base_request = %{
      method: request_data.method,
      url: url,
      headers: HttpUtils.normalize_headers(request_data.headers),
      host: HttpUtils.extract_host_from_url(url),
      path: extract_path_from_uri(request_data.uri),
      query_string: extract_query_from_uri(request_data.uri),
      scheme: scheme,
      client_ip: request_data.client_ip,
      request_id: request_data[:request_id] || HttpUtils.generate_request_id(),
      tenant_id: tenant_id,
      # Include body for body transformations (only for non-streaming bodies)
      body: get_transformable_body(request_data)
    }

    # Add port with proper default based on scheme
    request = Map.put(base_request, :port, HttpUtils.extract_port_from_request(base_request))

    # Apply routing rules through the engine (with per-user version override if set)
    rule_version_override = get_in(request_data, [:auth_info, :rule_version])

    rule_opts =
      if rule_version_override, do: [rule_version_override: rule_version_override], else: []

    {:ok, transformed, matching_rules} =
      RoutingRuleEngine.apply_rules(request, tenant_id, rule_opts)

    # Extract configuration overrides from first matching rule
    rule_overrides = extract_rule_overrides(matching_rules)

    # Update request_data with transformations
    request_data
    |> Map.merge(%{
      headers: transformed.headers,
      path: transformed.path,
      transformed_url: transformed.url,
      original_url: url,
      routing_rules_applied: matching_rules != [],
      matching_rules: matching_rules,
      request_id: request.request_id,
      # Configuration overrides from rule metadata
      rule_overrides: rule_overrides,
      # Pass through compiled rules tracking fields
      compiled_rules_version: transformed[:compiled_rules_version],
      rule_evaluation_time_us: transformed[:rule_evaluation_time_us],
      rule_evaluation_mode: transformed[:rule_evaluation_mode],
      # Pass through the record_execution flag
      record_execution: transformed[:record_execution]
    })
    |> maybe_update_body(transformed, request_data)
    |> update_uri_from_transformed(transformed)
  rescue
    error ->
      Logger.error("Error applying routing rules: #{inspect(error)}")
      request_data
  end

  defp update_uri_from_transformed(request_data, transformed) do
    # Update the URI if the host or path changed
    cond do
      # Check if URL was transformed
      transformed[:url] && transformed.url != request_data[:original_url] ->
        uri = URI.parse(transformed.url)

        # Reconstruct the URI in the format expected by the proxy, preserving query string
        path_with_query =
          if uri.query do
            "#{uri.path || "/"}?#{uri.query}"
          else
            uri.path || "/"
          end

        new_uri = {:abs_path, path_with_query}

        Map.put(request_data, :uri, new_uri)

      # Check if only path was transformed
      transformed[:path] && transformed.path != extract_path_from_uri(request_data.uri) ->
        # Update the URI with the new path while preserving query string if any
        query = extract_query_from_uri(request_data.uri)
        new_path = if query, do: "#{transformed.path}?#{query}", else: transformed.path
        Map.put(request_data, :uri, {:abs_path, new_path})

      true ->
        request_data
    end
  end

  # Extract body from request_data for transformations
  # Only non-streaming bodies can be transformed
  defp get_transformable_body(request_data) do
    body = Map.get(request_data, :body)

    case body do
      # Streaming body - can't transform
      {:stream, _} -> nil
      # Binary body - can transform
      binary when is_binary(binary) -> binary
      # Nil or other - no body
      _ -> nil
    end
  end

  # Update body in request_data if it was transformed
  defp maybe_update_body(merged_data, transformed, original_request_data) do
    original_body = get_transformable_body(original_request_data)
    transformed_body = transformed[:body]

    # Only update if body was actually transformed
    if transformed_body != nil and transformed_body != original_body do
      Map.put(merged_data, :body, transformed_body)
    else
      merged_data
    end
  end

  defp extract_query_from_uri({:abs_path, path}) do
    # Extract query string from path if present
    case String.split(path, "?", parts: 2) do
      [_path_only, query] -> query
      [_path_only] -> nil
    end
  end

  defp extract_query_from_uri({:absoluteURI, _, _, _, path}) do
    # Extract query string from absoluteURI path if present
    case String.split(path, "?", parts: 2) do
      [_path_only, query] -> query
      [_path_only] -> nil
    end
  end

  defp extract_query_from_uri(_), do: nil

  defp generate_request_id do
    HttpUtils.generate_request_id()
  end

  # Rule override extraction and parsing helpers

  defp extract_rule_overrides([]), do: %{}

  defp extract_rule_overrides(matching_rules) do
    # First matching rule wins for configuration overrides
    case List.first(matching_rules) do
      nil ->
        %{}

      rule ->
        metadata = Map.get(rule, :metadata, %{})

        %{}
        |> maybe_put(:retry_policy, parse_retry_policy(metadata["retry_policy"]))
        |> maybe_put(:timeout_ms, parse_timeout(metadata["timeout_ms"]))
        |> maybe_put(:protocol_preference, parse_protocol(metadata["protocol_preference"]))
        |> maybe_put(:websocket_enabled, parse_boolean(metadata["websocket_enabled"]))
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_add_override(opts, _key, nil), do: opts
  defp maybe_add_override(opts, key, value), do: Keyword.put(opts, key, value)

  defp parse_retry_policy(nil), do: nil
  defp parse_retry_policy("disabled"), do: :disabled
  defp parse_retry_policy("safe"), do: :safe
  defp parse_retry_policy("idempotent"), do: :idempotent
  defp parse_retry_policy("all_methods"), do: :all_methods
  defp parse_retry_policy(_), do: nil

  defp parse_timeout(nil), do: nil

  defp parse_timeout(value) when is_integer(value) and value > 0 and value <= 600_000,
    do: value

  defp parse_timeout(value) when is_binary(value) do
    case Integer.parse(value) do
      {timeout, ""} when timeout > 0 and timeout <= 600_000 -> timeout
      _ -> nil
    end
  end

  defp parse_timeout(_), do: nil

  defp parse_protocol(nil), do: nil
  defp parse_protocol("http1"), do: :http1
  defp parse_protocol("http1_only"), do: :http1
  defp parse_protocol("http2"), do: :http2
  defp parse_protocol("prefer_http2"), do: :http2
  defp parse_protocol("auto"), do: :http1
  defp parse_protocol(_), do: nil

  defp parse_boolean(nil), do: nil
  defp parse_boolean(true), do: true
  defp parse_boolean(false), do: false
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(_), do: nil

  # Record client-to-proxy SSL handshake errors.
  # Also records an inbound connection so the cert error can be linked to it.
  # Returns the inbound_connection_id for the caller to pass to close_connection/3.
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

  # Record a mocked exchange to the database via ExchangeBuffer pipeline.
  # This avoids direct Ash/Ecto inserts that overwhelm the DB pool under high load.
  defp record_mock_exchange(
         request_data,
         response,
         response_time_us,
         tenant_id,
         user_id,
         mock_response,
         auth_info
       ) do
    # Build the URL from request data
    url = build_url_from_request(request_data)
    record_id = Uniq.UUID.uuid7()

    # Extract test metadata from mock_response (mock_response is a map, not a struct)
    metadata = Map.get(mock_response, :metadata, %{})
    test_id = Map.get(metadata, :test_id)
    test_execution_id = Map.get(metadata, :test_execution_id)

    # Store request body using BodyStorage
    request_storage =
      store_body_for_mock_recording(
        request_data[:body],
        get_header(request_data[:headers], "content-type"),
        "req_#{record_id}",
        tenant_id,
        url
      )

    # Store response body using BodyStorage
    response_storage =
      store_body_for_mock_recording(
        response.body,
        extract_content_type(get_header(response.headers, "content-type")),
        "res_#{record_id}",
        tenant_id,
        url
      )

    exchange_data = %{
      # Request data
      method: request_data[:method] || "GET",
      url: url,
      request_headers: request_data[:headers] || %{},
      query_params: extract_query_params(request_data),
      request_text_body: request_storage.text_body,
      request_binary_body: request_storage.binary_body,
      request_body_file_path: request_storage.file_path,
      request_content_type: get_header(request_data[:headers], "content-type"),
      request_body_size: request_storage.size,
      request_storage_type: request_storage.storage_type,
      request_is_truncated: request_storage.is_truncated,
      client_ip: request_data[:client_ip],
      user_agent: get_header(request_data[:headers], "user-agent"),
      requested_at: DateTime.utc_now(),
      auth_method: Map.get(auth_info, :auth_method),
      auth_ip: Map.get(auth_info, :auth_ip),

      # Response data
      status_code: response.status,
      response_headers: normalize_headers_for_storage(response.headers),
      response_text_body: response_storage.text_body,
      response_binary_body: response_storage.binary_body,
      response_body_file_path: response_storage.file_path,
      response_content_type: extract_content_type(get_header(response.headers, "content-type")),
      response_body_size: response_storage.size,
      response_storage_type: response_storage.storage_type,
      response_is_truncated: response_storage.is_truncated,
      response_time_us: response_time_us,
      responded_at: DateTime.utc_now(),

      # Mock/Test tracking
      test_executed: true,
      executed_test_id: test_id,
      test_execution_id: test_execution_id,
      test_assertion_failed: Map.get(metadata, :assertion_failed, false),

      # Protocol data
      client_protocol: request_data[:client_protocol] || "HTTP/1.1",
      protocol_version: format_http_version(request_data[:version] || {1, 1}),
      protocol_negotiated: false,

      # Multitenancy
      tenant_id: tenant_id,
      proxy_user_id: user_id
    }

    # Route through HttpExchangeRecorder → ExchangeBuffer pipeline
    HttpExchangeRecorder.record_mock_exchange_async(exchange_data)
  end

  # Store body using BodyStorage for mock exchange recording
  defp store_body_for_mock_recording(nil, _content_type, _record_id, _tenant_id, _url) do
    empty_storage_result()
  end

  defp store_body_for_mock_recording("", _content_type, _record_id, _tenant_id, _url) do
    empty_storage_result()
  end

  defp store_body_for_mock_recording(
         {:stream_file, file_path, size},
         content_type,
         record_id,
         tenant_id,
         url
       ) do
    # Read first portion from file for inline storage
    case File.open(file_path, [:read, :binary, :raw]) do
      {:ok, file} ->
        data = IO.binread(file, streaming_threshold())
        File.close(file)

        case data do
          binary when is_binary(binary) ->
            store_body_via_body_storage(binary, content_type, record_id, tenant_id, url, size)

          _ ->
            %{empty_storage_result() | size: size}
        end

      {:error, _} ->
        %{empty_storage_result() | size: size}
    end
  end

  defp store_body_for_mock_recording(body, content_type, record_id, tenant_id, url)
       when is_binary(body) do
    store_body_via_body_storage(body, content_type, record_id, tenant_id, url, byte_size(body))
  end

  defp store_body_for_mock_recording(_other, _content_type, _record_id, _tenant_id, _url) do
    empty_storage_result()
  end

  defp store_body_via_body_storage(body, content_type, record_id, tenant_id, url, original_size) do
    case ReactiveProxy.BodyStorage.store_body(
           body,
           content_type || "application/octet-stream",
           record_id,
           tenant_id,
           %{},
           url,
           nil,
           false,
           original_size
         ) do
      {:ok, result} ->
        convert_storage_result(result, original_size)

      {:error, _} ->
        %{empty_storage_result() | size: original_size}
    end
  end

  defp convert_storage_result(result, original_size) do
    {text_body, binary_body} =
      case result[:storage_type] do
        :inline_text -> {result[:content], nil}
        :inline_binary -> {nil, result[:content]}
        :file -> {nil, nil}
        _ -> {nil, nil}
      end

    %{
      text_body: text_body,
      binary_body: binary_body,
      file_path: result[:file_path],
      size: original_size,
      storage_type: result[:storage_type],
      is_truncated: result[:is_truncated] || false
    }
  end

  defp empty_storage_result do
    %{
      text_body: nil,
      binary_body: nil,
      file_path: nil,
      size: 0,
      storage_type: :inline_text,
      is_truncated: false
    }
  end

  defp build_url_from_request(request_data) do
    scheme = request_data[:scheme] || "http"
    host = request_data[:host] || "unknown"
    port = request_data[:port]

    # Extract path and query string from :uri if :path/:query_string not set
    {path, query_string} = extract_path_and_query(request_data)

    # Build base URL
    url =
      if port && port != 80 && port != 443 do
        "#{scheme}://#{host}:#{port}#{path}"
      else
        "#{scheme}://#{host}#{path}"
      end

    # Add query string if present
    if query_string != "" do
      "#{url}?#{query_string}"
    else
      url
    end
  end

  # Extract path and query string from request_data, falling back to parsing :uri
  defp extract_path_and_query(request_data) do
    case {request_data[:path], request_data[:query_string]} do
      {nil, _} ->
        # No :path set — parse from :uri (SSL parsed requests)
        extract_path_and_query_from_uri(request_data[:uri])

      {path, query_string} ->
        {path, query_string || ""}
    end
  end

  defp extract_path_and_query_from_uri({:abs_path, full_path}) do
    case String.split(full_path, "?", parts: 2) do
      [path, query] -> {path, query}
      [path] -> {path, ""}
    end
  end

  defp extract_path_and_query_from_uri({:absoluteURI, _scheme, _host, _port, full_path}) do
    case String.split(to_string(full_path), "?", parts: 2) do
      [path, query] -> {path, query}
      [path] -> {path, ""}
    end
  end

  defp extract_path_and_query_from_uri(uri) when is_binary(uri) do
    # Handle absolute URIs (e.g. "http://localhost:8080/path?q=1") by extracting just the path
    case URI.parse(uri) do
      %URI{path: path, query: query} when is_binary(path) and path != "" ->
        {path, query || ""}

      _ ->
        case String.split(uri, "?", parts: 2) do
          [path, query] -> {path, query}
          [path] -> {path, ""}
        end
    end
  end

  defp extract_path_and_query_from_uri(_), do: {"/", ""}

  defp extract_query_params(request_data) do
    {_path, query_string} = extract_path_and_query(request_data)

    if query_string == "" do
      %{}
    else
      HttpUtils.parse_query_string(query_string)
    end
  end

  defp get_header(headers, header_name) when is_map(headers) do
    # Headers can be in different cases, so normalize
    normalized_headers =
      headers
      |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
      |> Map.new()

    Map.get(normalized_headers, String.downcase(header_name))
  end

  defp get_header(_, _), do: nil

  defp format_http_version({major, minor}), do: "HTTP/#{major}.#{minor}"
  defp format_http_version(_), do: "HTTP/1.1"

  defp normalize_headers_for_storage(headers) when is_map(headers) do
    # Ensure all header values are strings, not lists
    headers
    |> Enum.map(fn {k, v} ->
      value =
        case v do
          # Take first value if it's a list
          [first | _] -> first
          val when is_binary(val) -> val
          _ -> to_string(v)
        end

      {k, value}
    end)
    |> Map.new()
  end

  defp normalize_headers_for_storage(headers), do: headers

  defp extract_content_type(nil), do: nil
  # Take first if list
  defp extract_content_type([first | _]), do: first
  defp extract_content_type(value) when is_binary(value), do: value
  defp extract_content_type(_), do: nil

  # Build a snapshot of the response for spy test executions
  # Note: response_time_us here is the outbound (upstream) time, not the full proxy time.
  # This is intentional — spy assertions evaluate upstream latency, not proxy overhead.
  defp build_response_snapshot_for_spy(response, response_time_us) when is_map(response) do
    body = Map.get(response, :body) || Map.get(response, "body")
    headers = Map.get(response, :headers) || Map.get(response, "headers") || %{}

    status_code =
      Map.get(response, :status_code) || Map.get(response, "status_code") ||
        Map.get(response, :status) || Map.get(response, "status")

    # Truncate body for snapshot (limit to 10KB)
    truncated_body = truncate_body_for_snapshot(body)

    %{
      status_code: status_code,
      headers: normalize_headers_for_snapshot(headers),
      body: truncated_body,
      body_truncated: is_binary(body) && byte_size(body) > 10_000,
      response_time_us: response_time_us,
      timestamp: DateTime.utc_now()
    }
  end

  defp build_response_snapshot_for_spy(_, _), do: %{}

  defp truncate_body_for_snapshot(nil), do: nil
  defp truncate_body_for_snapshot(""), do: ""

  defp truncate_body_for_snapshot(body) when is_binary(body) do
    max_size = 10_000

    if byte_size(body) > max_size do
      String.slice(body, 0, max_size) <> "\n... [truncated]"
    else
      body
    end
  end

  defp truncate_body_for_snapshot(_), do: nil

  defp normalize_headers_for_snapshot(headers) when is_map(headers), do: headers

  defp normalize_headers_for_snapshot(headers) when is_list(headers) do
    Enum.into(headers, %{}, fn
      {k, v} when is_list(v) -> {to_string(k), Enum.join(v, ", ")}
      {k, v} -> {to_string(k), to_string(v)}
    end)
  end

  defp normalize_headers_for_snapshot(_), do: %{}

  defp outbound_adapter, do: StreamingHttpAdapter
end
