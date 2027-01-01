defmodule Alternera.Proxy.HttpProxyServer do
  @moduledoc """
  HTTP/HTTPS proxy server with SSL termination support using GenServer and :gen_tcp.
  """

  use GenServer
  require Logger
  alias Alternera.Proxy.AcceptWorkerSupervisor
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.BridgePolicy
  alias Alternera.Proxy.Connect
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.Proxy.ConnectionProtocolDetector
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.Http2Handler
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.ProxyProtocol
  alias Alternera.Proxy.SecureIngress
  alias Alternera.Proxy.TlsInfoExtractor

  alias Alternera.Proxy.Streaming.{
    Forwarder,
    H1Grammar,
    H1PoolForwarder,
    HeaderFold,
    Http1Head,
    PathSelector
  }

  alias Alternera.Settings
  alias Alternera.Settings.Defaults

  # Helper to get security configuration (pre-auth flood protection)
  # Precedence: :proxy (env var overrides) -> :proxy_defaults (config.exs)
  defp get_security_config(key, default) do
    proxy_config = Application.get_env(:alternera, :proxy, [])
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])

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
      {Alternera.Proxy.HttpExchangeRecorder, :body_preview_size},
      Defaults.body_preview_size()
    )

    :persistent_term.put(
      {Alternera.Accounts.ApiKeyCache, :ttl_ms},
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

        # Feature 029: one boot-time status line for the secure-ingress
        # config (endpoint cert usable? plaintext policy?). Never raises.
        SecureIngress.log_boot_status()

        # TLS 1.3 session resumption needs a per-listener ticket tracker
        # keyed to this listen socket's lifetime (it dies with the socket
        # and is restarted here on the next init). Never raises; without it
        # the TLS leg simply runs full handshakes.
        SecureIngress.SessionTickets.init_tracker(listen_socket)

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
      [:alternera, :shutdown, :start],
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
      [:alternera, :shutdown, :complete],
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
    ConnectionTracker.close_disabled_tenants()

    # Not in this process, which has the listener: the read may wait for the
    # database.
    Task.Supervisor.start_child(Alternera.TaskSupervisor, &ConnectionTracker.close_gone_clients/0)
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
            # Synchronous: once it returns, the admission server can no longer
            # reclaim the token and close this socket under the handler.
            complete_admission_token(admission_token)
            handle_protocol_result(result, socket, connection_id, real_client_ip)

          {:error, :ip_limit_exceeded} ->
            # Too many connections from this IP - reject immediately
            release_admission_token(admission_token)
            Logger.warning("Connection rejected: per-IP limit exceeded for #{real_client_ip}")

            ProxyHelpers.send_error_response(
              socket,
              503,
              "Service Unavailable - Too many connections from your IP"
            )

            ProxyHelpers.close_socket(socket)
        end

      {:error, reason} ->
        release_admission_token(admission_token)
        Logger.error("Failed to set socket options: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp resolve_client_ip(socket) do
    if Application.get_env(:alternera, :proxy_protocol_enabled, false) do
      case ProxyProtocol.read_header(socket) do
        {:ok, :unknown} ->
          ProxyHelpers.get_client_ip(socket)

        {:ok, client_ip} ->
          Logger.info("PROXY protocol: Real client IP is #{client_ip}")
          client_ip

        {:error, reason} ->
          Logger.warning("PROXY protocol error: #{inspect(reason)}, using socket IP")
          ProxyHelpers.get_client_ip(socket)
      end
    else
      ProxyHelpers.get_client_ip(socket)
    end
  end

  defp release_admission_token(nil), do: :ok
  defp release_admission_token(token), do: ConnectionAdmission.release_handshake(token)

  defp complete_admission_token(nil), do: :ok
  defp complete_admission_token(token), do: ConnectionAdmission.complete_handshake(token)

  defp handle_protocol_result({:ok, :http2_cleartext, initial_data}, socket, conn_id, client_ip) do
    if SecureIngress.plaintext_policy() == :deny do
      # Contract LB §1 deny row for h2c: log + telemetry + close, no bytes.
      refuse_plaintext(socket, :h2c, client_ip, _respond? = false)
    else
      handle_http2_connection(socket, initial_data, conn_id, client_ip)
    end
  end

  # Feature 029: TLS on the shared port. SecureIngress owns the handshake
  # and client-cert matching; every {:error, _} path has already logged,
  # counted, and closed the socket.
  defp handle_protocol_result({:ok, :tls, initial_data}, socket, conn_id, client_ip) do
    case SecureIngress.tls_accept(socket, initial_data, client_ip) do
      {:ok, accept} -> handle_tls_leg_connection(accept, conn_id, client_ip)
      {:error, _reason} -> :ok
    end
  end

  defp handle_protocol_result({:ok, :http1, initial_data}, socket, conn_id, client_ip) do
    if SecureIngress.plaintext_policy() == :deny do
      # Contract LB §1 deny row for plain H1: minimal 400 so a human
      # debugging a misconfigured client sees why, then close.
      refuse_plaintext(socket, :http1, client_ip, _respond? = true)
    else
      handle_http1_connection(socket, initial_data, conn_id, client_ip)
    end
  end

  defp handle_protocol_result({:error, reason}, socket, _conn_id, _client_ip) do
    :telemetry.execute(
      [:alternera, :connection, :closed],
      %{count: 1},
      %{reason: :protocol_detection_failed, error: reason}
    )

    Logger.warning("Protocol detection failed: #{inspect(reason)}")
    :gen_tcp.close(socket)
  end

  # Upper bound on the request head we will buffer while completing a
  # fragmented head for auth. Shared by the plain-path
  # `read_more_request_head/2` and the TLS-leg `read_more_request_head_ssl/2`;
  # matches the parse front door's cap.
  @max_request_head_bytes 65_536

  defp refuse_plaintext(socket, protocol, client_ip, respond?) do
    Logger.warning(
      "[SecureIngress] refusing plaintext #{protocol} connection from #{client_ip} " <>
        "(plaintext ingress policy: deny)"
    )

    :telemetry.execute(
      [:alternera, :secure_ingress, :plaintext_refused],
      %{count: 1},
      %{protocol: protocol}
    )

    if respond? do
      ProxyHelpers.send_to_socket(
        socket,
        "HTTP/1.1 400 Bad Request\r\n\r\nPlaintext proxy connections are disabled on this endpoint. Use TLS.\r\n"
      )
    end

    ProxyHelpers.close_socket(socket)
  end

  ## ── TLS-leg connection handling (feature 029) ─────────────────────────
  #
  # After SecureIngress terminates TLS, the decrypted stream carries the
  # SAME proxy protocol as a plain connection (absolute-form H1 + CONNECT).
  # Cert-authenticated connections carry their identity connection-scoped;
  # no-cert connections authenticate per request exactly like plain ones.

  defp handle_tls_leg_connection(accept, connection_id, client_ip) do
    %{ssl_socket: ssl_socket, identity: identity} = accept

    if ProxyHelpers.shutting_down?() do
      send_tls_leg_unavailable(accept)
      :ssl.close(ssl_socket)
    else
      ConnectionTracker.set_type_and_target(
        connection_id,
        :https,
        {:sync_socket, ssl_socket, :ssl}
      )

      case claim_slot_for_identity(identity) do
        :ok ->
          inbound = record_tls_leg_inbound(ssl_socket, client_ip, accept)

          read_first_tls_leg_data(
            ssl_socket,
            inbound,
            client_ip,
            identity,
            Map.get(accept, :buffered, "")
          )

        {:error, reason} ->
          Logger.warning(
            "[SecureIngress] tenant connection quota refused " <>
              "#{tls_leg_identity_kind(identity)} connection from #{client_ip}: " <>
              "#{inspect(reason)}"
          )

          send_tls_leg_unavailable(accept)
          :ssl.close(ssl_socket)
      end
    end
  end

  # Only authenticated identities can be quota-refused: a nil identity has no
  # tenant to claim a slot against, so `claim_slot_for_identity/1` returns
  # :ok for it and this never has to name that case.
  defp tls_leg_identity_kind(%{channel_auth: _}), do: "channel-authenticated"
  defp tls_leg_identity_kind(%{entry: _}), do: "cert-authenticated"

  # A relay channel is a verbatim byte relay, so a 503 status line would be
  # forwarded to an end client that may be speaking h2c or TLS and can only
  # report it as a framing error. Refuse the way the preamble path does:
  # close with zero bytes and let the relay surface the closed connection.
  defp send_tls_leg_unavailable(%{ssl_socket: ssl_socket} = accept) do
    unless SecureIngress.relay_channel?(accept) do
      _ = :ssl.send(ssl_socket, "HTTP/1.1 503 Service Unavailable\r\n\r\n")
    end

    :ok
  end

  defp claim_slot_for_identity(nil), do: :ok

  defp claim_slot_for_identity(%{entry: entry}) do
    case ConnectionAdmission.claim_tenant_slot(entry.tenant_id) do
      :ok ->
        ConnectionTracker.tag_current_tenant(entry.tenant_id)
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  # Password-authenticated rpsr/1 channel (feature 030): the tenant is known
  # at accept time, so the quota claim happens here exactly like the cert
  # case.
  defp claim_slot_for_identity(%{channel_auth: auth_info}) do
    case ConnectionAdmission.claim_tenant_slot(auth_info.tenant_id) do
      :ok ->
        ConnectionTracker.tag_current_tenant(auth_info.tenant_id)
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  # Returns a recorded row id when the tenant is known at handshake (cert
  # matched), or `{:pending, attrs}` when it is not (no cert): tenant_id is
  # NOT NULL on inbound_connections, so a handshake-time insert without a
  # tenant would be rejected by the database and the row silently lost.
  # The pending transport facts are inserted by
  # `ConnectionRecorder.materialize_pending_inbound/4` the moment
  # per-request auth names the tenant — the same point at which the plain
  # leg records its rows.
  defp record_tls_leg_inbound(ssl_socket, client_ip, accept) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = ProxyHelpers.get_socket_peername_port(ssl_socket)

    base_attrs =
      %{
        connection_id: connection_id,
        connection_type: :https,
        client_ip: client_ip,
        client_port: client_port,
        target_host: nil,
        target_port: nil,
        tls_to_proxy: true,
        handshake_duration_us: accept.handshake_duration_us
      }
      |> Map.merge(ConnectionRecorder.local_addr_attrs(ssl_socket))
      |> Map.merge(TlsInfoExtractor.extract_tls_info(ssl_socket))
      |> Map.merge(tls_leg_alpn_attrs(accept))
      |> Map.merge(tls_leg_proxy_cert_attrs())

    case accept.identity do
      nil ->
        {:pending, base_attrs}

      %{channel_auth: auth_info} = identity ->
        # Password-authenticated rpsr/1 channel (feature 030, D8): tenant
        # and user are known from the channel evaluation, so the row is born
        # fully attributed — with the asserted client-ip when the preamble
        # carried one (D7; only ever honored on authenticated channels).
        ConnectionRecorder.record_inbound_open(
          base_attrs
          |> apply_preamble_attribution(identity)
          |> Map.put(:tenant_id, auth_info.tenant_id)
          |> Map.put(:auth_method, ProxyHelpers.auth_method_to_string(auth_info.method))
          |> Map.merge(ConnectionRecorder.client_attrs(auth_info))
        )

      %{fingerprint: fingerprint, entry: entry} = identity ->
        # Under auth_match :all with :password the certificate alone has
        # NOT authenticated the connection — credentials are still owed on
        # the first request head. Leave the row unattributed until they
        # arrive (dispatch_cert_authenticated stamps it), so a connection
        # that 407s never leaves an audit row claiming it authenticated.
        # :ip extras were already enforced at handshake, so those are done.
        # Feature 030: an rpsr/1 preamble that satisfied the :password
        # extra (password_satisfied) leaves nothing owed — born attributed,
        # with the asserted client-ip (D7/D8).
        {auth_method, user_attrs} =
          if :password in SecureIngress.required_extras(entry) and
               not Map.get(identity, :password_satisfied, false) do
            {nil, %{}}
          else
            {ProxyHelpers.auth_method_to_string(SecureIngress.cert_method_atom(entry)),
             ConnectionRecorder.client_attrs(%{
               client_id: entry.client_id,
               display_name: entry.display_name
             })}
          end

        ConnectionRecorder.record_inbound_open(
          base_attrs
          |> apply_preamble_attribution(identity)
          |> Map.put(:tenant_id, entry.tenant_id)
          |> Map.put(:auth_method, auth_method)
          |> Map.put(:client_cert_fingerprint, fingerprint)
          |> Map.merge(user_attrs)
        )
    end
  rescue
    e ->
      Logger.error("[SecureIngress] failed to record TLS-leg inbound connection: #{inspect(e)}")
      nil
  end

  # D7: an authenticated channel's asserted client address replaces the
  # observed relay address on the row — as a PAIR. Recording the asserted
  # ip beside the relay's observed ephemeral port would fabricate an
  # ip:port that existed on neither side; when the preamble asserted no
  # port, the row's port is nil rather than borrowed.
  defp apply_preamble_attribution(base_attrs, identity) do
    case Map.get(identity, :preamble_client_ip) do
      nil ->
        base_attrs

      asserted_ip ->
        base_attrs
        |> Map.put(:client_ip, asserted_ip)
        |> Map.put(:client_port, Map.get(identity, :preamble_client_port))
    end
  end

  # The TLS-leg "inbound" handle is either a recorded row id (cert matched
  # at handshake), `{:pending, attrs}` (no cert — insert deferred until
  # auth), or nil (recording failed). Close paths need the id-or-nil view.
  defp tls_leg_inbound_id({:pending, _attrs}), do: nil
  defp tls_leg_inbound_id(inbound), do: inbound

  # The certificate THIS proxy presented to terminate the connection the row
  # describes — the ingress endpoint cert, matching the row's other TLS
  # fields, which all come from the outer handshake. The plain leg records
  # the equivalent for its MITM leaf in `perform_ssl_handshake/9`; the TLS
  # leg recorded nothing, leaving `proxy_cert_fingerprint` nil on every
  # secure-ingress row. `extract_proxy_cert_info/1` is cache-backed, so this
  # is an ETS read per connection, not a file read.
  defp tls_leg_proxy_cert_attrs do
    case SecureIngress.cert_paths() do
      %{certfile: certfile} -> TlsInfoExtractor.extract_proxy_cert_info(certfile)
      _ -> %{}
    end
  end

  # TlsInfoExtractor doesn't cover ALPN (its MITM call sites record the
  # negotiated protocol separately) — same here.
  # Stamped by SecureIngress at accept time — the handshake result is fixed
  # for the life of the connection, so re-asking the ssl process for it
  # would be a second synchronous round trip for an answer already held.
  defp tls_leg_alpn_attrs(%{alpn_protocol: nil}), do: %{}
  defp tls_leg_alpn_attrs(%{alpn_protocol: protocol}), do: %{alpn_protocol: protocol}
  defp tls_leg_alpn_attrs(_accept), do: %{}

  defp read_first_tls_leg_data(ssl_socket, inbound, client_ip, identity, buffered) do
    :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])
    timeout = start_head_deadline()

    # Feature 030 (D2): on rpsr/1 connections the preamble parser may have
    # over-read into the verbatim client stream — those bytes ARE the
    # connection's first data, so no fresh recv may precede them.
    if buffered != "" do
      route_tls_leg_data(ssl_socket, buffered, inbound, client_ip, identity)
    else
      case :ssl.recv(ssl_socket, 0, timeout) do
        {:ok, data} ->
          route_tls_leg_data(ssl_socket, data, inbound, client_ip, identity)

        {:error, reason} ->
          Logger.debug("[SecureIngress] TLS-leg client sent no request: #{inspect(reason)}")
          ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)
      end
    end
  end

  defp route_tls_leg_data(ssl_socket, data, inbound, client_ip, identity) do
    case classify_tls_leg_data(data) do
      :connect ->
        tls_leg_connect(ssl_socket, data, inbound, client_ip, identity)

      :ambiguous ->
        # Too few bytes to tell the routable shapes apart. The preamble
        # parser's over-read hands this function relay-chosen fragment
        # boundaries, so without a re-read a fragmented CONNECT, h2c
        # preface or ClientHello would fall through to H1 dispatch
        # permanently and never be reclassified. Reading more is harmless
        # for H1 clients: they are mid-write of their own head.
        case read_more_request_head_ssl(ssl_socket, data) do
          {:ok, more} ->
            route_tls_leg_data(ssl_socket, more, inbound, client_ip, identity)

          {:error, reason} ->
            Logger.debug(
              "[SecureIngress] TLS-leg client vanished mid-classification: #{inspect(reason)}"
            )

            ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)
        end

      :h2c ->
        tls_leg_h2c(ssl_socket, data, inbound, client_ip, identity)

      :tls_in_tls ->
        # A TLS handshake record where a proxy request belongs: the peer is
        # speaking TLS INSIDE the TLS leg without a CONNECT to open a tunnel
        # first. A client configured for `https://` to the proxy while its
        # traffic already rides an established TLS leg double-wraps like this
        # — e.g. pointing a TLS-to-proxy client at the companion tunnel, which
        # is a verbatim byte relay and expects PLAIN forward-proxy bytes.
        # Falling through to H1 parses the ClientHello as a request line and
        # answers the handshake with a plaintext 400, which the peer can only
        # report as `{:unsupported_record_type, 72}` (72 is the "H" of
        # "HTTP/1.1"). Refuse loudly, like the h2c branch above.
        Logger.warning(
          "[SecureIngress] refusing TLS-in-TLS on the TLS leg from #{client_ip}: the " <>
            "decrypted stream opens with a TLS handshake record and no CONNECT preceded " <>
            "it — the client is running TLS to the proxy over an already-TLS leg"
        )

        ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)

      :h1 ->
        dispatch_tls_leg_streaming(ssl_socket, data, inbound, client_ip, identity)
    end
  end

  # What the decrypted stream opens with. `:ambiguous` means the bytes so
  # far are a proper prefix of a shape this routes somewhere other than H1 —
  # every such shape MUST be listed, because an unlisted one is silently
  # treated as H1 and never looked at again.
  defp classify_tls_leg_data(data) do
    cond do
      connect_request?(data) -> :connect
      connect_head_prefix?(data) -> :ambiguous
      h2_preface_prefix?(data) -> :ambiguous
      tls_record_prefix?(data) -> :ambiguous
      match?(<<"PRI ", _::binary>>, data) -> :h2c
      match?(<<0x16, 0x03, _::binary>>, data) -> :tls_in_tls
      true -> :h1
    end
  end

  # HTTP/2 prior-knowledge INSIDE the TLS leg. The endpoint's ALPN offers only
  # http/1.1, so an H2 client reaches us exactly the way it reaches the plain
  # port — by writing the preface — and refusing it stranded every h2c client
  # behind the companion relay (which is a verbatim byte relay: the client's
  # cleartext h2c becomes the TLS leg's payload).
  #
  # This is the plain leg's `handle_http2_connection/4` with two substitutions:
  # the TLS leg's identity rules replace its IP-only auth, and the H2 stack
  # runs on `socket_type: :ssl` — already supported end-to-end (`do_recv/3`,
  # `do_send/3`), as the CONNECT-MITM ALPN-h2 path proves.
  defp tls_leg_h2c(ssl_socket, data, inbound, client_ip, identity) do
    case tls_leg_h2c_identity(identity, client_ip) do
      {:ok, tenant_id, auth_info, password_owed_by} ->
        tls_leg_h2c_dispatch(
          ssl_socket,
          data,
          inbound,
          client_ip,
          tenant_id,
          auth_info,
          password_owed_by
        )

      :authenticate_first_headers ->
        tls_leg_h2c_serve_unidentified(ssl_socket, data, inbound, client_ip)
    end
  end

  # Who is this connection? The TLS leg usually has a client certificate,
  # which is a stronger identity than anything h2c could carry. Order: relay
  # channel or cert, then IP, then the first HEADERS frame's
  # `proxy-authorization` — the same fallback the plain port uses, so a
  # password-only h2c client is not pushed onto the cleartext port to send its
  # credentials. `Http2Handler` refuses the connection with
  # GOAWAY(HTTP_1_1_REQUIRED) when that fails too: the TLS leg 407s
  # unauthenticated H1 (`dispatch_tls_leg_streaming/5`), so admitting
  # unauthenticated H2 would be a hole that only exists because H2 has no 407.
  # Password-authenticated rpsr/1 channel (feature 030, D4): tenant and user
  # are known and nothing is owed — `require_password_user_id` never arms.
  # Direct h2c clients keep the 029 §8 mechanism below.
  defp tls_leg_h2c_identity(%{channel_auth: auth_info}, _client_ip) do
    {:ok, auth_info.tenant_id, auth_info, nil}
  end

  defp tls_leg_h2c_identity(%{entry: entry} = identity, client_ip) do
    method = SecureIngress.cert_method_atom(entry)

    auth_info = %{
      method: method,
      ip: Map.get(identity, :preamble_client_ip) || client_ip,
      tenant_id: entry.tenant_id,
      display_name: entry.display_name,
      client_id: entry.client_id,
      mock_version: entry.mock_version,
      spy_version: entry.spy_version
    }

    # auth_match :all with a :password extra: the cert established identity,
    # the credentials are still owed. There is no request head to peek here —
    # the first HEADERS frame is HPACK and belongs to the codec — so the
    # requirement rides into `Http2Handler`, which already decodes that frame
    # to find `:authority` and checks `proxy-authorization` in the same pass.
    # :ip extras were enforced at handshake (SecureIngress.tls_accept/3).
    # Feature 030: a preamble-satisfied :password (password_satisfied) leaves
    # nothing owed, so the codec-side check never arms (D4).
    if :password in SecureIngress.required_extras(entry) and
         not Map.get(identity, :password_satisfied, false) do
      {:ok, entry.tenant_id, auth_info, entry.client_id}
    else
      {:ok, entry.tenant_id, auth_info, nil}
    end
  end

  defp tls_leg_h2c_identity(nil = _identity, client_ip) do
    case Authenticator.authenticate(%{}, client_ip) do
      {:ok, _user_id, %{tenant_id: tenant_id} = auth_info} when not is_nil(tenant_id) ->
        {:ok, tenant_id, auth_info, nil}

      _ ->
        :authenticate_first_headers
    end
  end

  defp tls_leg_h2c_dispatch(
         ssl_socket,
         data,
         inbound,
         client_ip,
         tenant_id,
         auth_info,
         password_owed_by
       ) do
    if MapSet.member?(Settings.get_allowed_inbound_protocols_set(tenant_id), :h2c) do
      tls_leg_h2c_serve(
        ssl_socket,
        data,
        inbound,
        client_ip,
        tenant_id,
        auth_info,
        password_owed_by
      )
    else
      Logger.warning(
        "Protocol not allowed: tenant=#{tenant_id} protocol=h2c client_ip=#{client_ip} (TLS leg)"
      )

      _ = :ssl.send(ssl_socket, h2_goaway_frames())
      ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)
    end
  end

  defp tls_leg_h2c_serve(
         ssl_socket,
         data,
         inbound,
         client_ip,
         tenant_id,
         auth_info,
         password_owed_by
       ) do
    case ConnectionProtocolDetector.validate_http2_preface(ssl_socket, data, :ssl) do
      {:ok, remaining_data} ->
        inbound_id = tls_leg_h2c_inbound_id(inbound, tenant_id, auth_info)

        # The codec records the inbound_connections close itself on every
        # terminal path — no close-recording here.
        Http2Handler.dispatch_streaming_or_handle(
          ssl_socket,
          tenant_id,
          protocol: :http2_prior_knowledge,
          remaining_data: remaining_data,
          connection_id: Logger.metadata()[:con_id],
          client_ip: client_ip,
          user_id: Map.get(auth_info, :client_id),
          auth_info: Map.put(auth_info, :inbound_connection_id, inbound_id),
          socket_type: :ssl,
          settings_sent: false,
          require_password_user_id: password_owed_by
        )

      {:error, reason} ->
        Logger.warning(
          "[SecureIngress] invalid HTTP/2 preface on the TLS leg: #{inspect(reason)}"
        )

        ProxyHelpers.close_connection(
          ssl_socket,
          tls_leg_inbound_id(inbound),
          :invalid_h2_preface
        )
    end
  end

  # No certificate, no relay channel, no IP match: `Http2Handler` authenticates
  # the connection from its first HEADERS frame and runs the inbound-protocol,
  # path and quota checks itself once the tenant is known. The handshake's
  # pending row rides along so the H2 dispatcher materializes it — keeping its
  # TLS facts — instead of recording a second, bare one. A refused connection
  # never materializes it, like a 407 on this leg's H1.
  defp tls_leg_h2c_serve_unidentified(ssl_socket, data, inbound, client_ip) do
    case ConnectionProtocolDetector.validate_http2_preface(ssl_socket, data, :ssl) do
      {:ok, remaining_data} ->
        # With no identity at handshake, `record_tls_leg_inbound/3` returns
        # `{:pending, attrs}` — or nil when building those attrs raised (it
        # logged the error). In the nil case there is no row to materialize,
        # so `Http2Handler` records a fresh one for the tenant instead.
        pending_inbound =
          case inbound do
            {:pending, _attrs} -> inbound
            _ -> nil
          end

        Http2Handler.dispatch_streaming_or_handle(
          ssl_socket,
          nil,
          protocol: :http2_prior_knowledge,
          remaining_data: remaining_data,
          connection_id: Logger.metadata()[:con_id],
          client_ip: client_ip,
          user_id: nil,
          auth_info: %{},
          socket_type: :ssl,
          settings_sent: false,
          authenticate_first_headers: true,
          pending_inbound: pending_inbound
        )

      {:error, reason} ->
        Logger.warning(
          "[SecureIngress] invalid HTTP/2 preface on the TLS leg: #{inspect(reason)}"
        )

        ProxyHelpers.close_connection(
          ssl_socket,
          tls_leg_inbound_id(inbound),
          :invalid_h2_preface
        )
    end
  end

  # The TLS leg's inbound row: recorded at handshake when a cert matched,
  # still pending (no tenant known) otherwise. Materialize the pending case
  # now that auth has named the tenant, mirroring `route_tls_leg_data/5`'s H1
  # branch — without it the H2 exchanges reference a row that never existed.
  defp tls_leg_h2c_inbound_id({:pending, _attrs} = inbound, tenant_id, auth_info) do
    ConnectionRecorder.materialize_pending_inbound(
      inbound,
      tenant_id,
      ProxyHelpers.auth_method_to_string(Map.get(auth_info, :method)),
      auth_info
    )
  end

  defp tls_leg_h2c_inbound_id(inbound_id, _tenant_id, _auth_info), do: inbound_id

  defp tls_leg_connect(ssl_socket, data, inbound, client_ip, identity) do
    SecureIngress.handle_connect_over_tls(
      ssl_socket,
      data,
      client_ip,
      identity,
      inbound,
      &tls_leg_tunnel_plaintext/3
    )
  end

  # Plain HTTP (including a WebSocket upgrade) seen inside an intercepted
  # CONNECT tunnel on the TLS leg. Handed to SecureIngress as a closure for
  # the same reason Connect gets `h1_dispatch`: it keeps the callee out of a
  # module cycle with the front door. The tunnel's already-resolved auth
  # rides in, so inner requests never re-auth (the plain leg's `:pre_auth`
  # equivalent).
  #
  # `proxy_leg_tls: true` is what makes this correct: the `:sslsocket` here
  # is transport encryption to the PROXY, not a MITM'd HTTPS origin, so the
  # forwarder must dial the tunneled origin in the clear (`ws://` stays
  # `ws://`) rather than deriving :https from the socket type.
  defp tls_leg_tunnel_plaintext(ssl_socket, initial_data, dispatch_ctx) do
    %{
      tenant_id: tenant_id,
      user_id: user_id,
      auth_info: auth_info,
      client_ip: client_ip
    } = dispatch_ctx

    dispatch_authenticated_streaming(
      ssl_socket,
      initial_data,
      client_ip,
      tenant_id,
      user_id,
      auth_info,
      %{proxy_leg_tls: true}
    )
  end

  # Absolute-form H1 over the TLS leg. Cert identity (when present) is the
  # connection-scoped auth; otherwise per-request auth runs exactly like the
  # plain path. `proxy_leg_tls: true` rides the ctx so the forwarder derives
  # the upstream scheme from the request form, not the :sslsocket (LB §3).
  defp dispatch_tls_leg_streaming(ssl_socket, data, inbound, client_ip, nil = _identity) do
    case authenticate_for_streaming(data, client_ip) do
      {:error, reason} when reason in [:too_many_headers, :header_too_large] ->
        ProxyHelpers.send_error_response(ssl_socket, 431, "Request Header Fields Too Large")
        ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)

      {:error, :malformed_head} ->
        # A head that can never parse is answered now, not at deadline
        # (030 D15) — same class of rejection the forwarder produces.
        ProxyHelpers.send_error_response(ssl_socket, 400, "Bad Request")
        ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)

      :unauthenticated ->
        send_unauthenticated_streaming_response(ssl_socket, client_ip)
        ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)

      :unchecked ->
        send_unauthenticated_streaming_response(
          ssl_socket,
          client_ip,
          :authentication_unavailable
        )

        ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)

      :incomplete ->
        case read_more_request_head_ssl(ssl_socket, data) do
          {:ok, more} ->
            route_tls_leg_data(ssl_socket, more, inbound, client_ip, nil)

          {:error, :head_too_large} ->
            refuse_oversized_head(ssl_socket, data)
            ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)

          {:error, _reason} ->
            ProxyHelpers.close_connection(ssl_socket, tls_leg_inbound_id(inbound), :normal)
        end

      {tenant_id, user_id, auth_info} ->
        # No cert ⇒ the row was deferred at handshake (no tenant yet);
        # insert it now that auth has named the tenant and user.
        inbound_id =
          ConnectionRecorder.materialize_pending_inbound(
            inbound,
            tenant_id,
            ProxyHelpers.auth_method_to_string(Map.get(auth_info, :method)),
            auth_info
          )

        auth_info = Map.put(auth_info, :inbound_connection_id, inbound_id)

        dispatch_authenticated_streaming(
          ssl_socket,
          data,
          client_ip,
          tenant_id,
          user_id,
          auth_info,
          %{proxy_leg_tls: true}
        )
    end
  end

  # Password-authenticated rpsr/1 channel (feature 030, D4): the connection
  # arrived fully authenticated — dispatch with the connection-scoped
  # auth_info, no per-request auth. The row was recorded at handshake.
  #
  # A `Proxy-Authorization` header on the request is IGNORED (and stripped
  # before upstream). The relay authenticates the channel and IS the
  # identity for everything it carries, so a client-supplied credential
  # cannot re-point the connection at another client. Honoring it would
  # mean verifying an arbitrary credential on every request — an unmetered
  # password-guessing oracle whose success is observable through the served
  # tenant's rules — and would let a credential from another tenant serve on
  # a row and quota claimed for this one.
  defp dispatch_tls_leg_streaming(ssl_socket, data, inbound, client_ip, %{channel_auth: auth_info}) do
    auth_info = Map.put(auth_info, :inbound_connection_id, tls_leg_inbound_id(inbound))

    dispatch_authenticated_streaming(
      ssl_socket,
      data,
      Map.get(auth_info, :ip) || client_ip,
      auth_info.tenant_id,
      auth_info.client_id,
      auth_info,
      %{proxy_leg_tls: true}
    )
  end

  defp dispatch_tls_leg_streaming(
         ssl_socket,
         data,
         inbound_id,
         client_ip,
         %{entry: entry} = identity
       ) do
    # Unified auth model: the cert established the identity. Under
    # auth_match :all the non-cert methods are also owed — :ip was already
    # enforced at handshake (SecureIngress.tls_accept/3); the
    # request-scoped :password member is enforced here on the head request,
    # UNLESS the rpsr/1 channel preamble already satisfied it (feature 030,
    # D4 — password_satisfied skips straight to the authenticated dispatch).
    method = SecureIngress.cert_method_atom(entry)
    attributed_ip = Map.get(identity, :preamble_client_ip) || client_ip

    if :password in SecureIngress.required_extras(entry) and
         not Map.get(identity, :password_satisfied, false) do
      tls_leg_require_password(ssl_socket, data, inbound_id, client_ip, entry, method)
    else
      dispatch_cert_authenticated(ssl_socket, data, inbound_id, attributed_ip, entry, method)
    end
  end

  # auth_match :all with :password selected: the certificate established
  # the connection, but the request must ALSO carry credentials resolving
  # to the SAME client. Enforced on the request head that starts the
  # connection's traffic; a mismatch answers 407 and closes (the streaming
  # path's existing unauthenticated behavior — per-request credential
  # mixing on a kept-alive connection is not a thing the streaming path
  # supports). Uses resolve_password_credentials/2, NOT authenticate/2:
  # the full policy evaluation cannot see certs and would wrongly re-fail
  # the already-satisfied :client_cert method.
  defp tls_leg_require_password(ssl_socket, data, inbound_id, client_ip, entry, method) do
    case peek_request_headers(data) do
      {:ok, headers} ->
        verdict = tls_leg_password_check(headers, client_ip, entry)
        act_on_tls_leg_password(verdict, ssl_socket, data, inbound_id, client_ip, entry, method)

      :incomplete ->
        # Genuinely incomplete only — a never-parseable head took the
        # :malformed_head branch below instead of recursing here until the
        # deadline with zero bytes to the client (030 D15 / defect 2).
        case read_more_request_head_ssl(ssl_socket, data) do
          {:ok, more} ->
            tls_leg_require_password(ssl_socket, more, inbound_id, client_ip, entry, method)

          {:error, :head_too_large} ->
            # The answer every other path on this leg gives an oversized
            # head (`route_tls_leg_data/5`), not a silent close.
            refuse_oversized_head(ssl_socket, data)
            ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)

          {:error, _} ->
            ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)
        end

      {:error, :malformed_head} ->
        # The same rejection the other identity paths produce for these
        # bytes, at the same speed — behavior parity, not a new shape.
        ProxyHelpers.send_error_response(ssl_socket, 400, "Bad Request")
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)

      {:error, _reason} ->
        ProxyHelpers.send_error_response(ssl_socket, 431, "Request Header Fields Too Large")
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)
    end
  end

  defp act_on_tls_leg_password(:ok, ssl_socket, data, inbound_id, client_ip, entry, method),
    do: dispatch_cert_authenticated(ssl_socket, data, inbound_id, client_ip, entry, method)

  defp act_on_tls_leg_password(
         {kind, why},
         ssl_socket,
         _data,
         inbound_id,
         client_ip,
         entry,
         _method
       ) do
    Logger.warning("[SecureIngress] auth_match :all client #{entry.client_id}: #{why}")

    case kind do
      :refuse ->
        send_unauthenticated_streaming_response(ssl_socket, client_ip)

      :unchecked ->
        send_unauthenticated_streaming_response(
          ssl_socket,
          client_ip,
          :authentication_unavailable
        )
    end

    ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)
  end

  # The verdict on the request's credentials, and for a refusal the reason
  # the log line gives. The wire answer is `send_unauthenticated_streaming_response/2`'s:
  # 429 for a blocked source, 407 otherwise.
  defp tls_leg_password_check(headers, client_ip, entry) do
    if credential_check_blocked?(headers, client_ip) do
      {:refuse,
       "request credentials from blocked IP #{client_ip} not checked (rate limited) — 429"}
    else
      case Authenticator.resolve_password_credentials(headers, client_ip) do
        {:ok, user_id} when user_id == entry.client_id ->
          :ok

        {:error, :authentication_unavailable} ->
          {:unchecked, "request credentials could not be checked (lookup failed) — 407"}

        _other ->
          {:refuse, "request credentials missing or resolving to a different user — 407"}
      end
    end
  end

  defp dispatch_cert_authenticated(ssl_socket, data, inbound_id, client_ip, entry, method) do
    auth_info = %{
      method: method,
      ip: client_ip,
      tenant_id: entry.tenant_id,
      display_name: entry.display_name,
      client_id: entry.client_id,
      mock_version: entry.mock_version,
      spy_version: entry.spy_version,
      inbound_connection_id: inbound_id
    }

    # Authentication is complete now (any :all password extra has been
    # satisfied), so the connection row may claim it — see
    # record_tls_leg_inbound, which deliberately left it unattributed.
    if inbound_id do
      ConnectionRecorder.update_inbound_auth(
        inbound_id,
        ProxyHelpers.auth_method_to_string(method),
        auth_info
      )
    end

    dispatch_authenticated_streaming(
      ssl_socket,
      data,
      client_ip,
      entry.tenant_id,
      entry.client_id,
      auth_info,
      %{proxy_leg_tls: true}
    )
  end

  # The answer to a head that passed `@max_request_head_bytes` before it was
  # complete, on either leg. `431` is only honest once there are header
  # fields; when the request line itself never ended inside the cap, the
  # method or the target is what is oversized, and that is a `400`
  # (`Http1Head.head_too_large_kind/1`, the split `H1PoolForwarder` and the
  # reverse door make). The head is read to its end before authentication,
  # so this loop is where an oversized head now stops, for a client the
  # address would have authenticated as well.
  defp refuse_oversized_head(socket, buffer) do
    case Http1Head.head_too_large_kind(buffer) do
      :header_fields ->
        ProxyHelpers.send_error_response(socket, 431, "Request Header Fields Too Large")

      :request_line ->
        ProxyHelpers.send_error_response(socket, 400, "Bad Request")
    end
  end

  # ssl-flavored twin of read_more_request_head/2 (the :inet variant).
  defp read_more_request_head_ssl(ssl_socket, buffer) do
    remaining = head_deadline_remaining()

    cond do
      byte_size(buffer) >= @max_request_head_bytes ->
        {:error, :head_too_large}

      remaining <= 0 ->
        {:error, :head_timeout}

      true ->
        :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])

        case :ssl.recv(ssl_socket, 0, remaining) do
          {:ok, more} -> {:ok, buffer <> more}
          {:error, _reason} = error -> error
        end
    end
  end

  # The request head gets ONE overall budget per connection, not a fresh one
  # per recv: re-arming the timeout on every read lets a client trickle a
  # byte just under it forever and hold the connection open, bounded only by
  # @max_request_head_bytes (SecureIngress.read_connect_head/2 carries the
  # same deadline for the CONNECT head). Per-connection process, so the
  # dictionary is the natural home — the head is one bounded phase of this
  # process's life and the streaming path never re-enters it.
  defp start_head_deadline do
    budget_ms = ProxyHelpers.get_inbound_timeout(:initial_request_timeout_ms, 30_000)
    Process.put(:tls_leg_head_deadline, System.monotonic_time(:millisecond) + budget_ms)
    budget_ms
  end

  defp head_deadline_remaining do
    case Process.get(:tls_leg_head_deadline) do
      nil -> ProxyHelpers.get_inbound_timeout(:initial_request_timeout_ms, 30_000)
      deadline -> deadline - System.monotonic_time(:millisecond)
    end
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
        # T044 dispatch: route through PathSelector. A preface carries no
        # headers, so the source IP is the only identity available here. When
        # it resolves no client, `Http2Handler` authenticates the
        # connection from the `proxy-authorization` of its first HEADERS frame
        # (`authenticate_first_headers: true`) and refuses it when that fails
        # too — never serves it tenant-less.
        {tenant_id, ip_auth_info} =
          case Authenticator.authenticate(%{}, client_ip) do
            {:ok, _uid, %{tenant_id: tid} = info} -> {tid, info}
            _ -> {nil, %{}}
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
          # The codec records the inbound_connections close itself (on every
          # terminal path, including errors) — no close-recording here.
          Http2Handler.dispatch_streaming_or_handle(
            socket,
            tenant_id,
            protocol: :http2_prior_knowledge,
            remaining_data: remaining_data,
            connection_id: connection_id,
            client_ip: client_ip,
            user_id: Map.get(ip_auth_info, :client_id),
            # Connection-level attribution from the IP auth above.
            ip_auth_info: ip_auth_info,
            # The same identity goes to the codec, as it does on HTTP/1.1 and
            # on the TLS leg. Handed an empty map, every exchange of an
            # address-authenticated connection was anonymous: no client
            # on the row, no recording opt-out, no pinned rule version, and
            # the test-control headers refused for want of a client.
            auth_info: ip_auth_info,
            authenticate_first_headers: is_nil(tenant_id),
            socket_type: :gen_tcp,
            settings_sent: false
          )
        end

      {:error, reason} ->
        Logger.error("Invalid HTTP/2 preface: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp handle_http1_connection(socket, initial_data, connection_id, real_client_ip, opts \\ []) do
    # Check the shutdown flag BEFORE registering in ConnectionTracker to avoid
    # wasted set_type/set_shutdown_target calls and stale ETS entries when the
    # handler bails immediately. The accept_worker's `after` block still calls
    # unregister, so entries are cleaned either way, but this is cleaner.
    if ProxyHelpers.shutting_down?() do
      Logger.info(
        "[proxy-shutdown] rejecting fresh HTTP/1.1 connection from #{real_client_ip} with 503 — proxy shutting down"
      )

      ProxyHelpers.send_error_response(socket, 503, "Service Unavailable - Proxy shutting down")
      :gen_tcp.close(socket)
    else
      # Type and socket in one write: the socket is the shutdown target, so
      # the drain coordinator can nudge an idle handler parked in
      # :gen_tcp.recv after the soft drain window, and a snapshot taken
      # mid-pair can never see :http with no target.
      ConnectionTracker.set_type_and_target(
        connection_id,
        :http,
        {:sync_socket, socket, :gen_tcp}
      )

      # The first bytes of the head are `initial_data`: its one budget starts
      # here (see `start_plain_head_deadline/0`).
      start_plain_head_deadline()
      do_handle_http1_connection(socket, initial_data, connection_id, real_client_ip, opts)
    end
  end

  defp do_handle_http1_connection(socket, initial_data, connection_id, real_client_ip, opts) do
    # Plain HTTP/1.1 is served by the streaming substrate. `{:continue, data}`
    # routes to the shared parse front door, which handles only CONNECT/MITM
    # tunnel establishment, with every byte read so far: `data` is longer than
    # `initial_data` when the first read ended inside the word `CONNECT`. A
    # non-CONNECT request that still reaches it — e.g. a fragmented
    # Proxy-Authorization head that auth couldn't resolve yet — is refused there.
    case maybe_dispatch_streaming(socket, initial_data, real_client_ip, opts) do
      :handled ->
        :ok

      {:continue, head_data} ->
        do_handle_http1_connection_parse(socket, head_data, connection_id, real_client_ip)
    end
  end

  defp maybe_dispatch_streaming(socket, initial_data, real_client_ip, opts) do
    # CONNECT requests are HTTPS tunnel-establishment and require MITM/tunnel
    # handling; the byte-faithful path forwards plain HTTP/1.1 only.
    #
    # Only a DEFINITE CONNECT (full `"CONNECT "` method token present) routes
    # to the parse front door here. A fragment too short to decide the method
    # (e.g. the first recv returned only `"CONN"`) flows INTO the streaming
    # dispatch, which reads the rest of the head and re-checks (W8.12). We
    # must NOT optimistically route short prefixes here: the front door only
    # serves CONNECT, so a method that merely shares a prefix (`COPY`,
    # `CHECKOUT`, …) would be wrongly refused.
    if connect_request?(initial_data) do
      {:continue, initial_data}
    else
      do_maybe_dispatch_streaming(socket, initial_data, real_client_ip, opts)
    end
  end

  @doc false
  # W8.12: whether `data` is (or, while still a short fragment, could still
  # become) a CONNECT request. `true` only for a definite CONNECT or a
  # fragment that is a strict prefix of the `"CONNECT "` method token — a
  # fragment whose bytes already diverge can never become one. Used to
  # re-check after head completion in the `:incomplete` dispatch branch.
  #
  # Public (`@doc false`) for the unit tests.
  def connect_bound_initial_data?(data) do
    connect_request?(data) or connect_head_prefix?(data)
  end

  defp connect_request?(<<"CONNECT ", _::binary>>), do: true
  defp connect_request?(_), do: false

  defp connect_head_prefix?(data) when byte_size(data) > 0 and byte_size(data) < 8 do
    data == binary_part("CONNECT ", 0, byte_size(data))
  end

  defp connect_head_prefix?(_), do: false

  # The h2c twin of connect_head_prefix?: a strict prefix of "PRI " too
  # short for route_tls_leg_data's `<<"PRI ", _>>` match to fire.
  defp h2_preface_prefix?(data) when byte_size(data) > 0 and byte_size(data) < 4 do
    data == binary_part("PRI ", 0, byte_size(data))
  end

  defp h2_preface_prefix?(_), do: false

  # The TLS-in-TLS twin of the two prefix sniffs above. The refusal match
  # needs the handshake byte AND the major version byte, so a lone 0x16
  # would otherwise fall through to H1 dispatch and be answered with a
  # plaintext 400 instead of the loud diagnostic.
  defp tls_record_prefix?(<<0x16>>), do: true
  defp tls_record_prefix?(_), do: false

  # Resolve tenant_id for streaming dispatch from the request head in
  # `initial_data` and the source address. A partial-head case returns
  # `:incomplete` (the full head wasn't present yet).
  @doc false
  # Resolve the tenant for streaming dispatch and classify the outcome. Three
  # results:
  #   * `{tenant_id, user_id, info}` — authenticated.
  #   * `:unauthenticated` — the FULL request head was present and no tenant
  #     resolved, or the head carries a credential and the source is over the
  #     failed-auth threshold, in which case the credential was not verified.
  #     Definitive: safe to reject at the front door, with the 407 or 429
  #     `send_unauthenticated_streaming_response/2` picks.
  #   * `:unchecked` — as `:unauthenticated`, but the proxy could not check
  #     the credential (a lookup the database did not answer): answered the
  #     same, not counted against the address (`AuthRateLimiter.record_failure/2`).
  #   * `:incomplete` — the head wasn't fully present in `initial_data`, so
  #     whether the client presents a `Proxy-Authorization` is not known yet.
  #     NOT definitive — a valid header-authed tenant may still be in the
  #     unread bytes, so callers MUST NOT 407 this case. The address is not
  #     consulted either: a presented credential is evaluated before it
  #     (`Authenticator.authenticate/2`), and authenticating a registered
  #     address here would serve its user before the credential was read.
  # Exposed for unit testing.
  def authenticate_for_streaming(initial_data, real_client_ip) do
    # `Authenticator.authenticate/2` expects a header map (not a list), and
    # reads a present `Proxy-Authorization` before it looks at the address —
    # so the headers are peeked up-front for every tenant, address-only ones
    # included.
    case peek_request_headers(initial_data) do
      {:ok, headers} ->
        if credential_check_blocked?(headers, real_client_ip) do
          :unauthenticated
        else
          case Authenticator.authenticate(headers, real_client_ip) do
            {:ok, user_id, %{tenant_id: tenant_id} = info} ->
              {tenant_id, user_id, info}

            {:error, :authentication_unavailable} ->
              :unchecked

            _ ->
              :unauthenticated
          end
        end

      :incomplete ->
        :incomplete

      {:error, _reason} = error ->
        # Head exceeded the security limits (too many / oversized headers) —
        # surface it so the dispatcher can refuse with 431 before auth.
        error
    end
  end

  # A source over the failed-auth threshold does not get the credential it
  # presents verified: the answer would tell it whether a guess was right,
  # and every check costs a Bcrypt round or a database read. `CONNECT`
  # (`process_request/3`) and h2c (`Http2Handler`) refuse in the same order.
  # Only a request that carries a credential is gated: one without verifies
  # nothing, and an address-authenticated client may share its address with
  # the source that failed.
  defp credential_check_blocked?(headers, client_ip) do
    Map.has_key?(headers, "proxy-authorization") and AuthRateLimiter.blocked?(client_ip)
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

  @doc """
  Marks this node as draining so a load balancer polling `GET /up` takes it
  out of rotation, while the node keeps accepting and serving normally.

  See `Alternera.Proxy.ProxyHelpers.start_draining/0` for the semantics
  and why this is not the same flag as the shutdown one. Exposed here because
  this is the module an operator reaches for over RPC.
  """
  @spec start_draining() :: :ok
  defdelegate start_draining(), to: ProxyHelpers

  @doc """
  Clears a preemptive drain, putting the node back in the rotation.
  """
  @spec stop_draining() :: :ok
  defdelegate stop_draining(), to: ProxyHelpers

  @doc "True while a preemptive drain is in effect."
  @spec draining?() :: boolean()
  defdelegate draining?(), to: ProxyHelpers

  @doc false
  # Exposed for unit testing. Returns `{:ok, headers_map}` when the head is
  # complete in `initial_data`, `:incomplete` when more bytes are needed,
  # `{:error, :too_many_headers | :header_too_large}` when the head exceeds the
  # configured security limits (header-bomb protection — the streaming front
  # door's analog of the legacy `read_headers_acc` cap, restored so an oversized
  # head is refused with 431 rather than parsed and auth-rejected), or
  # `{:error, :malformed_head}` when the bytes already violate the request
  # grammar and can NEVER parse (feature 030 D15 — treating that as
  # `:incomplete` made the password-check path sit silent for the whole head
  # deadline while every other identity path answered 400 in milliseconds).
  # Header keys are downcased so callers can do
  # `Map.get(headers, "proxy-authorization")` regardless of how the client
  # cased the original header.
  def peek_request_headers(initial_data) do
    if Http1Head.malformed_first_line?(initial_data) do
      {:error, :malformed_head}
    else
      case :binary.split(initial_data, "\r\n\r\n") do
        [head, _rest] -> parse_peeked_head(head)
        [_incomplete] -> :incomplete
      end
    end
  end

  # Header parse shared with the serving path (Http1Head.parse_headers/1):
  # lines without a colon are DROPPED, not fatal — the forwarder serves such
  # heads, so refusing them here would make the auth peek stricter than the
  # paths it guards (030 D15 behavior parity: same bytes, same answer).
  defp parse_peeked_head(head) do
    header_block =
      case :binary.split(head, "\r\n") do
        [_request_line, rest] -> rest
        [_request_line] -> ""
      end

    lines = Http1Head.header_lines(header_block)
    headers = Http1Head.parse_header_lines(lines)

    # Shared with the serving path so the two cannot enforce different
    # numbers. This peek only ever sees a head that arrived COMPLETE in the
    # first read — it answers `:incomplete` otherwise — so it is a pre-auth
    # fast path, never the enforcement point. `H1PoolForwarder` re-checks the
    # assembled head, which is what closes the split-write bypass (F12).
    case Http1Head.validate_head_limits(lines, headers) do
      :ok -> {:ok, Map.new(headers)}
      {:error, _reason} = error -> error
    end
  end

  defp do_maybe_dispatch_streaming(socket, initial_data, real_client_ip, opts) do
    # W8.14: plain HTTP seen inside an already-authenticated CONNECT tunnel
    # carries the tunnel's resolved auth in `:pre_auth` — reuse it instead of
    # re-authenticating the inner request from scratch. The inner requests
    # carry no Proxy-Authorization (that was consumed by the CONNECT), so a
    # header-authed tenant would otherwise fail IP re-auth and 407 in a loop.
    # `nil` (the normal front-door entry) falls through to socket auth.
    auth_result =
      case Keyword.get(opts, :pre_auth) do
        {_tenant_id, _user_id, _info} = pre -> pre
        _ -> authenticate_for_streaming(initial_data, real_client_ip)
      end

    case auth_result do
      {:error, reason} when reason in [:too_many_headers, :header_too_large] ->
        # Header-bomb protection: the request head exceeded the configured
        # header count/size limits. Refuse with 431 before doing any auth or
        # forwarding work (restores the legacy `read_headers_acc` cap).
        ProxyHelpers.send_error_response(
          socket,
          431,
          "Request Header Fields Too Large"
        )

        ProxyHelpers.close_socket(socket)
        :handled

      {:error, :malformed_head} ->
        # The bytes already violate the request grammar and can never
        # parse — answer 400 now instead of reading more until the head
        # deadline (030 D15).
        ProxyHelpers.send_error_response(socket, 400, "Bad Request")
        ProxyHelpers.close_socket(socket)
        :handled

      :unauthenticated ->
        # Full request head present and no tenant resolves — definitively
        # unauthenticated. Mirror `process_request`'s auth-rate-limit handling:
        # an IP already over the failure threshold is refused with 429, all
        # other unauthenticated requests record a failure and get 407. Without
        # the `blocked?/1` check the front door could only ever return 407, so a
        # brute-force source was never rate-limited (Stage 1, Route 2b). A
        # blocked source that presented a credential arrives here with it
        # unverified (`credential_check_blocked?/2`).
        send_unauthenticated_streaming_response(socket, real_client_ip)
        ProxyHelpers.close_socket(socket)
        :handled

      :unchecked ->
        send_unauthenticated_streaming_response(
          socket,
          real_client_ip,
          :authentication_unavailable
        )

        ProxyHelpers.close_socket(socket)
        :handled

      :incomplete ->
        # Route 2a: the request head wasn't fully present in `initial_data`, so
        # nothing could be authenticated yet: a Proxy-Authorization may be in
        # the unread bytes, and it is read before the address is. Read more
        # of the head from the socket and retry. Bounded by the head-size cap
        # so a slow or oversized head can't stall or DoS.
        handle_incomplete_streaming_head(socket, initial_data, real_client_ip, opts)

      {tenant_id, user_id, auth_info} ->
        dispatch_authenticated_streaming(
          socket,
          initial_data,
          real_client_ip,
          tenant_id,
          user_id,
          auth_info
        )
    end
  end

  defp send_unauthenticated_streaming_response(socket, real_client_ip, reason \\ nil) do
    if AuthRateLimiter.blocked?(real_client_ip) do
      ProxyHelpers.send_error_response(
        socket,
        429,
        "Too Many Requests - Please try again later"
      )
    else
      AuthRateLimiter.record_failure(real_client_ip, reason)
      ProxyHelpers.send_to_socket(socket, Authenticator.build_auth_required_response())
    end
  end

  defp handle_incomplete_streaming_head(socket, initial_data, real_client_ip, opts) do
    case read_more_request_head(socket, initial_data) do
      {:ok, more_data} ->
        :telemetry.execute(
          [:alternera, :streaming, :head_completion],
          %{bytes: byte_size(more_data)},
          %{transport: :tcp}
        )

        # Head just completed — re-check CONNECT-ness (W8.12): the first
        # fragment may have been a strict prefix of `"CONNECT "` that we
        # optimistically routed here; now that the full head is in hand,
        # a real CONNECT must go back to the parse front door, with the
        # bytes read here: they are no longer in the socket.
        if connect_bound_initial_data?(more_data) do
          {:continue, more_data}
        else
          do_maybe_dispatch_streaming(socket, more_data, real_client_ip, opts)
        end

      {:error, :head_too_large} ->
        refuse_oversized_head(socket, initial_data)
        ProxyHelpers.close_socket(socket)
        :handled

      {:error, _reason} ->
        # Client closed or timed out before completing the head.
        ProxyHelpers.close_socket(socket)
        :handled
    end
  end

  # `extra_ctx` is merged into the forwarder ctx — the TLS-leg dispatch
  # (feature 029) passes `%{proxy_leg_tls: true}` so the forwarder derives
  # the upstream scheme from the request form instead of the :sslsocket.
  defp dispatch_authenticated_streaming(
         socket,
         initial_data,
         real_client_ip,
         tenant_id,
         user_id,
         auth_info,
         extra_ctx \\ %{}
       ) do
    # The head is complete, or the connection would not be here.
    clear_plain_head_deadline()

    # Both streaming H1 entries (plain and the TLS leg) authenticate per
    # request and meet here; the tag lets disabling the tenant close this
    # connection (ConnectionTracker.close_tenant/2).
    ConnectionTracker.tag_current_tenant(tenant_id)

    cond do
      not MapSet.member?(
        Settings.get_allowed_inbound_protocols_set(tenant_id),
        :http1
      ) ->
        Logger.warning(
          "Protocol not allowed: tenant=#{tenant_id} protocol=http1 client_ip=#{real_client_ip}"
        )

        ProxyHelpers.refuse_inbound_protocol(socket)
        ProxyHelpers.close_socket(socket)
        :handled

      not h1_outbound_reachable?(tenant_id) ->
        # Tenant's `allowed_outbound_protocols` permits neither an H1
        # outbound (:http1 / :https1) nor an H2 outbound the H1→H2 bridge
        # could serve (:h2c / :h2 with `bridge_h1_to_h2_setting/1` not
        # :disabled). Symmetric with `compute_alpn_protocols/2` on the TLS
        # side, which advertises http/1.1 for h2-only outbound because the
        # bridge serves it. Fine-grained scheme matching (cleartext → :h2c,
        # TLS → :h2) is the forwarder's job: `H1PoolForwarder.forward/2`
        # runs `BridgePolicy.check_outbound_policy/3` per request and refuses
        # mismatches there. Refuse here only when NO outbound could ever
        # serve, with the same status and body as that refusal
        # (`BridgePolicy.refusal_status/0`), instead of a failed upstream
        # attempt.
        outbound = Settings.get_allowed_outbound_protocols_set(tenant_id)

        Logger.warning(
          "Outbound protocol not allowed: tenant=#{tenant_id} protocol=http1 " <>
            "allowed=#{inspect(MapSet.to_list(outbound))}"
        )

        ProxyHelpers.send_closing_text_error(
          socket,
          BridgePolicy.refusal_status(),
          BridgePolicy.refusal_body(:protocol_not_allowed)
        )

        ProxyHelpers.close_socket(socket)
        :handled

      true ->
        claim_slot_and_dispatch(
          socket,
          initial_data,
          real_client_ip,
          tenant_id,
          user_id,
          auth_info,
          extra_ctx
        )
    end
  end

  # Tenant connection quota for streaming H1 — every authenticated plain-port
  # request, the TLS leg's, and the plaintext inside a CONNECT tunnel funnel
  # through here. Connections that already claimed (a cert or relay-channel
  # identity at handshake, the CONNECT that opened the tunnel) claim again
  # from the same handler pid, which `claim_tenant_slot/1` treats as a no-op.
  # The slot is held by this process for the life of the connection,
  # including a WebSocket session: `WebSocketRelay.relay/3` blocks here until
  # the session ends. Released by `ProxyHelpers.close_socket/1`, with
  # ConnectionAdmission's DOWN monitor as the backstop.
  defp claim_slot_and_dispatch(
         socket,
         initial_data,
         real_client_ip,
         tenant_id,
         user_id,
         auth_info,
         extra_ctx
       ) do
    case maybe_claim_tenant_slot(tenant_id) do
      :ok ->
        dispatch_after_inbound_check(
          socket,
          initial_data,
          real_client_ip,
          tenant_id,
          user_id,
          auth_info,
          extra_ctx
        )

      {:error, :tenant_quota_exceeded} ->
        Logger.warning(
          "Tenant quota exceeded for #{tenant_id}, rejecting streaming connection " <>
            "from #{real_client_ip}"
        )

        ProxyHelpers.send_error_response(
          socket,
          503,
          "Service Unavailable - Connection quota exceeded"
        )

        ProxyHelpers.close_socket(socket)
        :handled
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
        H1PoolForwarder.bridge_h1_to_h2_setting(tenant_id) !=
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
    _ = :gen_tcp.send(socket, h2_goaway_frames())
    :gen_tcp.close(socket)
  end

  # SETTINGS + GOAWAY(HTTP_1_1_REQUIRED), the "don't retry me as H2" refusal.
  # HTTP_1_1_REQUIRED is 0x0D (RFC 7540 §7/§11.4), NOT 0x0B (which is
  # ENHANCE_YOUR_CALM). Compliant clients (Mint, curl ≥7.66) retry over
  # HTTP/1.1 only on 0x0D. Matches `H2HolderCodec`'s @h2_http1_1_required.
  # Shared with the TLS leg, which sends the same bytes over `:ssl`.
  defp h2_goaway_frames do
    settings_frame = <<0::24, 0x4::8, 0x0::8, 0::1, 0::31>>
    goaway_payload = <<0::1, 0::31, 0x0D::32>>

    goaway_frame =
      <<byte_size(goaway_payload)::24, 0x7::8, 0::8, 0::1, 0::31, goaway_payload::binary>>

    settings_frame <> goaway_frame
  end

  # Route 2a: read one more chunk of the request head from the socket so auth can
  # resolve a Proxy-Authorization tenant whose header spanned multiple TCP
  # segments. Bounded by `@max_request_head_bytes`. Mirrors the parse front
  # door's raw recv; `:gen_tcp.recv(socket, 0, _)` blocks for at least one byte
  # or a timeout, so the caller's retry loop always makes progress or terminates.
  defp read_more_request_head(socket, buffer) do
    remaining = plain_head_remaining()

    cond do
      byte_size(buffer) >= @max_request_head_bytes ->
        {:error, :head_too_large}

      remaining <= 0 ->
        {:error, :head_timeout}

      true ->
        :inet.setopts(socket, [{:packet, :raw}, {:active, false}])

        case :gen_tcp.recv(socket, 0, remaining) do
          {:ok, more} -> {:ok, buffer <> more}
          {:error, _reason} = error -> error
        end
    end
  end

  # The plain leg's twin of `start_head_deadline/0`: the first request head
  # of a connection gets ONE budget, `initial_request_timeout_ms` from the
  # moment its first bytes are in hand, whichever path reads the rest of it
  # (the streaming dispatcher's retry loop, or the parse front door a
  # `CONNECT` takes). A fresh timeout per read let an unauthenticated client
  # hold its connection by sending a little inside each one. Its own key, so
  # a TLS leg that follows on this process (a decrypted `CONNECT` tunnel)
  # never meets a deadline that belonged to the plain head before it.
  defp start_plain_head_deadline do
    budget_ms = ProxyHelpers.get_inbound_timeout(:initial_request_timeout_ms, 30_000)
    Process.put(:plain_leg_head_deadline, System.monotonic_time(:millisecond) + budget_ms)
    :ok
  end

  # Cleared once the first head is complete: the later heads of a keep-alive
  # connection on the parse path are timed from their own first read.
  defp clear_plain_head_deadline do
    Process.delete(:plain_leg_head_deadline)
    :ok
  end

  # What is left of the budget; the whole of it when no first head is being
  # read. May be zero or negative.
  defp plain_head_remaining do
    case Process.get(:plain_leg_head_deadline) do
      nil -> ProxyHelpers.get_inbound_timeout(:initial_request_timeout_ms, 30_000)
      deadline -> deadline - System.monotonic_time(:millisecond)
    end
  end

  # As a `recv` timeout: never negative. Zero makes the read answer
  # `{:error, :timeout}` at once unless the bytes are already there.
  defp plain_head_timeout, do: max(plain_head_remaining(), 0)

  defp dispatch_after_inbound_check(
         socket,
         initial_data,
         real_client_ip,
         tenant_id,
         _user_id,
         auth_info,
         extra_ctx
       ) do
    case PathSelector.select_streaming(:http1, tenant_id, []) do
      {:streaming, decision} ->
        Logger.debug(
          "[streaming] dispatching HTTP/1.1 connection from #{real_client_ip} (tenant=#{tenant_id})"
        )

        # Record the inbound TCP connection here if it hasn't been
        # recorded already. The streaming path never goes through
        # `handle_http_request`, which records it for CONNECT, so without
        # this call http_exchange.inbound_connection_id stays nil for
        # every exchange (FR-033a).
        inbound_connection_id =
          ConnectionRecorder.recorded_inbound(auth_info, fn ->
            record_inbound_for_streaming(socket, real_client_ip, tenant_id, auth_info)
          end)

        streaming_auth_info =
          auth_info
          |> Map.take([
            :method,
            :ip,
            :tenant_id,
            :display_name,
            :client_id,
            # Per-client dispatch overrides. Without these the
            # mock/spy version selection collapses to whatever the tenant
            # has active.
            :mock_version,
            :spy_version,
            # Internal-token replays may opt out of being recorded; the flag
            # rides into the codec's recording ctx.
            :record_exchange,
            # A credential-carrying internal fetch (auth-profile token).
            :redact_credentials,
            # The trace an internal sender records the request in
            # (`Proxy.TraceContext`).
            :trace_id,
            # The token an auth-profile token fetch is fetching: a pipeline
            # call must not wait for it (`Plugins.Request`).
            :token_fetch,
            # The environment a replay chose (`Proxy.RequestEnvironment`).
            :chosen_environment,
            # A simulation run's login (`Simulated.outside_run?/2`).
            :run_login,
            # Who is told what the request's pipelines redact
            # (`InternalHttpClient`).
            :redaction_to,
            # One of the assistant's own model calls (`Alternera.AssistantTraffic`).
            :assistant_traffic
          ])
          |> Map.put(:inbound_connection_id, inbound_connection_id)

        ctx =
          Map.merge(
            %{
              decision: {:streaming, decision},
              tenant_id: tenant_id,
              client_ip: real_client_ip,
              auth_info: streaming_auth_info,
              inbound_connection_id: inbound_connection_id
            },
            extra_ctx
          )

        result =
          Forwarder.handle_connection(
            socket,
            ctx,
            initial_data: initial_data
          )

        case result do
          :hijacked ->
            # ws upgrade: the streaming path handed the socket to WebSocketRelay.
            # Ownership is gone — closing it here (a non-owning process) would
            # tear down the live relay. It records its own inbound close.
            :handled

          _ ->
            # The streaming Forwarder owns the connection end-to-end. Close
            # the inbound and we're done.
            ProxyHelpers.close_socket(socket)
            :handled
        end

      :refuse ->
        # Defensive: PathSelector never returns `:refuse` for `:http1`
        # inbound (h2c rides streaming via H2cUpgrade; protocol_mismatch is
        # bridged).
        Logger.warning(
          "[streaming] unexpected :refuse path decision (tenant=#{tenant_id}) — refusing 502"
        )

        ProxyHelpers.send_error_response(socket, 502, "Bad Gateway")
        ProxyHelpers.close_socket(socket)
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

    # Bound on one blocking write to the client. Idle connections are reaped
    # separately, by `monitoring.connection_idle_timeout_s`.
    #
    # `send_timeout_close`: after a send timeout the number of bytes actually
    # written is unknown, so the socket cannot be reused, only closed.
    send_timeout = ProxyHelpers.get_inbound_timeout(:send_timeout_ms, 30_000)
    :ok = :inet.setopts(socket, send_timeout: send_timeout, send_timeout_close: true)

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

        request_data = take_draft_header(request_data)

        # Add client_protocol to request data
        request_data_with_protocol = Map.put(request_data, :client_protocol, "HTTP/1.1")

        Logger.debug("Parsed request: #{inspect(request_data_with_protocol, pretty: true)}")

        clear_plain_head_deadline()
        process_request(socket, request_data_with_protocol, connection_id)

      {:error, :timeout} ->
        Logger.warning(
          "Initial request timeout (#{ProxyHelpers.get_inbound_timeout(:initial_request_timeout_ms, 30_000)}ms)"
        )

        ProxyHelpers.send_error_response(
          socket,
          408,
          "Request Timeout - Client took too long to send initial request"
        )

        :gen_tcp.close(socket)

      {:error, :etimedout} ->
        # Handle timeout from recv operations
        Logger.warning("Request body timeout")

        ProxyHelpers.send_error_response(
          socket,
          408,
          "Request Timeout - Client took too long to send request body"
        )

        :gen_tcp.close(socket)

      {:error, :too_many_headers} ->
        Logger.warning("Request rejected: too many headers")

        ProxyHelpers.send_error_response(
          socket,
          431,
          "Request Header Fields Too Large - Too many headers"
        )

        ProxyHelpers.lingering_close_socket(socket)

      {:error, :header_too_large} ->
        Logger.warning("Request rejected: header value too large")

        ProxyHelpers.send_error_response(
          socket,
          431,
          "Request Header Fields Too Large - Header value exceeds size limit"
        )

        ProxyHelpers.lingering_close_socket(socket)

      {:error, reason} ->
        Logger.error("Failed to parse request: #{inspect(DraftCall.mask(reason))}")
        ProxyHelpers.send_error_response(socket, 400, "Bad Request")
        ProxyHelpers.lingering_close_socket(socket)
    end
  end

  # A draft token leaves the head before the head is logged, matched or
  # recorded (`Proxy.DraftCall`); `Connect` refuses the CONNECT that had one.
  defp take_draft_header(request_data) do
    case DraftCall.take_map(request_data.headers) do
      {nil, _headers} ->
        request_data

      {presented, headers} ->
        Map.merge(request_data, %{headers: headers, presented_draft: presented})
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
          case read_headers_with_buffer(socket, remaining) do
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
          timeout = plain_head_timeout()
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
    timeout = plain_head_timeout()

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

  # The header lines after the request line, from the bytes already read and,
  # when the blank line is not among them, from the socket. Returns
  # {:ok, headers, body_buffer}; body_buffer is what the same read held past
  # the blank line.
  defp read_headers_with_buffer(socket, buffer) do
    case parse_headers_from_buffer(buffer) do
      :need_more_data -> read_rest_of_head(socket, buffer, 0, header_line_deadline())
      result -> result
    end
  end

  # Reads until the blank line, keeping every byte: the cut between two
  # segments can be anywhere, inside a header line too. A line has
  # `headers_timeout_ms` to end, inside what is left of the head's one budget,
  # so a read that ends no line does not renew it. `lines` is how many have
  # ended. The limits are applied to what has arrived, before the next read.
  defp read_rest_of_head(socket, buffer, lines, deadline) do
    with :ok <- check_unfinished_head(buffer),
         {:ok, more} <- recv_head_bytes(socket, deadline) do
      buffer = buffer <> more

      case parse_headers_from_buffer(buffer) do
        :need_more_data ->
          ended = length(:binary.matches(buffer, "\r\n"))
          deadline = if ended > lines, do: header_line_deadline(), else: deadline
          read_rest_of_head(socket, buffer, ended, deadline)

        {:ok, headers, rest} ->
          give_back(socket, headers, rest)

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp header_line_deadline do
    System.monotonic_time(:millisecond) +
      ProxyHelpers.get_inbound_timeout(:headers_timeout_ms, 10_000)
  end

  defp recv_head_bytes(socket, deadline) do
    line_timeout = max(deadline - System.monotonic_time(:millisecond), 0)
    :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
    :gen_tcp.recv(socket, 0, min(line_timeout, plain_head_timeout()))
  end

  defp check_unfinished_head(buffer) when byte_size(buffer) >= @max_request_head_bytes,
    do: {:error, :header_too_large}

  defp check_unfinished_head(buffer) do
    # What follows the last line end is a line in the making, unless it is
    # nothing or the first byte of the blank line.
    {ended, [last]} = buffer |> String.split("\r\n") |> Enum.split(-1)

    case String.trim_trailing(last, "\r") do
      "" -> check_head_limits(ended)
      unfinished -> check_head_limits(ended ++ [unfinished])
    end
  end

  # What a client sent right behind its head belongs to the tunnel, which
  # reads it from the socket.
  defp give_back(_socket, headers, ""), do: {:ok, headers, ""}

  defp give_back(socket, headers, rest) do
    case :gen_tcp.unrecv(socket, rest) do
      :ok ->
        {:ok, headers, ""}

      {:error, reason} = error ->
        Logger.warning(
          "Could not push back #{byte_size(rest)} bytes read past a CONNECT head: #{inspect(reason)}"
        )

        error
    end
  end

  # A head with no header line: the blank line follows the request line.
  defp parse_headers_from_buffer("\r\n" <> rest), do: {:ok, %{}, rest}

  defp parse_headers_from_buffer(buffer) do
    case String.split(buffer, "\r\n\r\n", parts: 2) do
      [headers_str, rest] ->
        lines = String.split(headers_str, "\r\n")

        with :ok <- check_head_limits(lines) do
          {:ok, header_map(lines), rest}
        end

      _ ->
        :need_more_data
    end
  end

  # F12 (CONNECT/MITM door): count and measure EVERY head line — colon-less
  # junk included — matching `Http1Head.validate_head_limits/2` semantics at
  # the forwarding doors. Filtering to parseable lines FIRST let a head-bomb
  # of unparseable lines walk past both operator-configured limits on this
  # door only.
  defp check_head_limits(lines) do
    max_count = get_security_config(:max_header_count, 100)
    max_size = get_security_config(:max_header_size_bytes, 8192)

    cond do
      length(lines) > max_count -> {:error, :too_many_headers}
      Enum.any?(lines, &(byte_size(&1) > max_size)) -> {:error, :header_too_large}
      true -> :ok
    end
  end

  defp header_map(lines) do
    Enum.reduce(lines, %{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [key, value] ->
          # HTTP/1.1 allows multiple headers with same name
          # Combine them with comma separator per RFC 7230 Section 3.2.2
          value = H1Grammar.trim_ows(value)
          Map.update(acc, key, value, &HeaderFold.join(key, &1, value))

        _ ->
          acc
      end
    end)
  end

  defp read_headers(socket, connection_id) do
    max_header_count = get_security_config(:max_header_count, 100)
    max_header_size = get_security_config(:max_header_size_bytes, 8192)
    read_headers_acc(socket, %{}, connection_id, 0, max_header_count, max_header_size)
  end

  defp read_headers_acc(socket, headers, connection_id, count, max_count, max_size) do
    # Each header line has its own timeout, inside what is left of the first
    # head's one budget (the whole budget when this is a later head).
    headers_timeout =
      min(ProxyHelpers.get_inbound_timeout(:headers_timeout_ms, 10_000), plain_head_timeout())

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
          Logger.warning("HTTP parsing error in a line of #{IO.iodata_length(data)} bytes")
          {:error, {:http_error, data}}

        {:error, reason} ->
          {:error, reason}
      end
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
      ProxyHelpers.send_error_response(socket, 429, "Too Many Requests - Please try again later")
      ProxyHelpers.close_socket(socket)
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
            # Disabling the tenant closes this connection (ConnectionTracker.close_tenant/2).
            ConnectionTracker.set_tenant(connection_id, tenant_id)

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

            ProxyHelpers.send_error_response(
              socket,
              503,
              "Service Unavailable - Connection quota exceeded"
            )

            ProxyHelpers.close_socket(socket)
        end

      # Blocked while this password waited to be checked
      # (`AuthRateLimiter.check_password/2`).
      {:error, :rate_limited} ->
        Logger.warning("Request from blocked IP #{request_data.client_ip} (rate limited)")

        ProxyHelpers.send_error_response(
          socket,
          429,
          "Too Many Requests - Please try again later"
        )

        ProxyHelpers.close_socket(socket)

      {:error, reason} ->
        Logger.warning(
          "Authentication failed for IP #{request_data.client_ip}: #{inspect(reason)}"
        )

        # Record failed auth attempt for rate limiting (one the proxy could
        # not check is not the client's: `record_failure/2`)
        AuthRateLimiter.record_failure(request_data.client_ip, reason)

        # Send 407 Proxy Authentication Required and close
        response = Authenticator.build_auth_required_response()
        ProxyHelpers.send_to_socket(socket, response)
        ProxyHelpers.close_socket(socket)
    end
  end

  defp dispatch_authenticated_request(
         socket,
         %{method: "CONNECT"} = request_data,
         request_data_with_user,
         user_id,
         auth_info,
         tenant_id,
         connection_id
       ) do
    # Emit connect_setup telemetry (auth + pre-processing time)
    process_start_time =
      Map.get(request_data, :process_start_time, System.monotonic_time(:microsecond))

    setup_duration = System.monotonic_time(:microsecond) - process_start_time

    :telemetry.execute(
      [:alternera, :hot_path, :connect_setup],
      %{duration: setup_duration},
      %{method: "CONNECT", client_ip: request_data.client_ip, tenant_id: tenant_id}
    )

    # Carry the front-door H1 handler in request_data so Connect can dispatch
    # plain HTTP seen inside a CONNECT tunnel without a Connect -> HttpProxyServer
    # module cycle. Passed explicitly through the already-threaded request_data
    # map (read in Connect as request_data.h1_dispatch).
    #
    # W8.14: the closure captures the REAL connection_id (the pre-fix call
    # passed `user_id` into the connection_id slot — ConnectionTracker keyed
    # off a UUID, so the tunnel's inner H1 connection was untracked) and the
    # tunnel's already-resolved auth via `:pre_auth`, so inner plain-HTTP
    # requests reuse the CONNECT's authentication instead of re-authing (and
    # 407-looping for header-authed tenants).
    dispatch = fn socket, initial_data ->
      handle_http1_connection(socket, initial_data, connection_id, request_data.client_ip,
        pre_auth: {tenant_id, user_id, auth_info}
      )
    end

    request_data_with_dispatch = Map.put(request_data_with_user, :h1_dispatch, dispatch)

    Connect.handle_connect_request(socket, request_data_with_dispatch, connection_id)
  end

  defp dispatch_authenticated_request(
         socket,
         request_data,
         _request_data_with_user,
         _user_id,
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
      # Record plain HTTP inbound connection (once per connection). Attribution
      # comes from the resolved auth_info in scope — request_data on this path
      # is the ORIGINAL map (request_data_with_user is deliberately unused), so
      # request_data[:auth_info] carries at most the streaming-handoff
      # inbound_connection_id, never method/display_name.
      inbound_id = maybe_record_plain_http_connection(socket, request_data, tenant_id, auth_info)

      # The streaming path serves all plain HTTP/1.1 traffic; this clause is only
      # reachable when the request head was fragmented across TCP segments so
      # streaming auth dispatch returned `{:continue, _}` (CONNECT is handled by the
      # clause above). Nothing here can forward it, so refuse.

      Logger.warning(
        "[streaming] plain HTTP/1.1 reached the CONNECT-only front door " <>
          "(tenant=#{tenant_id} ip=#{request_data.client_ip}) — refusing 502"
      )

      ProxyHelpers.send_error_response(socket, 502, "Bad Gateway")
      ProxyHelpers.close_connection(socket, inbound_id, :normal)
    else
      Logger.warning(
        "Protocol not allowed: tenant=#{tenant_id} protocol=http1 client_ip=#{request_data.client_ip}"
      )

      ProxyHelpers.refuse_inbound_protocol(socket)
      ProxyHelpers.close_connection(socket, nil, :normal)
    end
  end

  # Tenant connection quota helper. Keep-alive idempotency (one claim per
  # connection) and the keep-alive tenant-switch case are handled inside
  # ConnectionAdmission, keyed by the handler pid — no per-connection state is
  # kept here. The slot is released via ProxyHelpers.close_socket/1 (and, as a
  # backstop, ConnectionAdmission's DOWN monitor when the handler dies).
  defp maybe_claim_tenant_slot(nil), do: :ok

  defp maybe_claim_tenant_slot(tenant_id) do
    ConnectionAdmission.claim_tenant_slot(tenant_id)
  end

  # --- Inbound connection recording ---

  # Record an inbound TCP connection from the streaming dispatch path.
  # The streaming codec path never goes through `handle_http_request`,
  # which records it for CONNECT — so without this call the http_exchange
  # row's `inbound_connection_id` stays nil for every exchange (FR-033a).
  defp record_inbound_for_streaming(socket, client_ip, tenant_id, auth_info) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = ProxyHelpers.get_socket_peername_port(socket)
    auth_method = Map.get(auth_info, :method)

    ConnectionRecorder.record_inbound_open(
      %{
        connection_id: connection_id,
        connection_type: :http,
        client_ip: client_ip,
        client_port: client_port,
        target_host: nil,
        target_port: nil,
        tenant_id: tenant_id,
        auth_method: ProxyHelpers.auth_method_to_string(auth_method)
      }
      |> Map.merge(ConnectionRecorder.client_attrs(auth_info))
      |> Map.merge(ConnectionRecorder.local_addr_attrs(socket))
    )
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
  defp maybe_record_plain_http_connection(socket, request_data, tenant_id, auth_info) do
    case get_in(request_data, [:auth_info, :inbound_connection_id]) do
      nil ->
        connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
        {client_port, _} = ProxyHelpers.get_socket_peername_port(socket)

        auth_method = Map.get(auth_info, :method)

        id =
          ConnectionRecorder.record_inbound_open(
            %{
              connection_id: connection_id,
              connection_type: :http,
              client_ip: request_data.client_ip,
              client_port: client_port,
              target_host: nil,
              target_port: nil,
              tenant_id: tenant_id,
              auth_method: ProxyHelpers.auth_method_to_string(auth_method)
            }
            |> Map.merge(ConnectionRecorder.client_attrs(auth_info))
            |> Map.merge(ConnectionRecorder.local_addr_attrs(socket))
          )

        id

      existing_id ->
        existing_id
    end
  end

  # Chunk size for streaming file-backed mock responses to the client (used by
  # the kept CONNECT/MITM mock-response sender via `send_ssl_response_to_client`).

  # UNUSED:   defp record_request(request_data, url, user_id \\ nil, auth_info \\ %{}) do
  # UNUSED:     # Extract query parameters from URL and get clean URL
  # UNUSED:     {query_params, clean_url} = extract_query_params_and_clean_url(url)
  # UNUSED:
  # UNUSED:     # Apply redaction to headers and query params before storage
  # UNUSED:     redacted_headers = Alternera.DataRedactor.redact_headers(request_data.headers)
  # UNUSED:     redacted_query_params = Alternera.DataRedactor.redact_query_params(query_params)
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
  # UNUSED:           redacted_body = Alternera.DataRedactor.redact_body(body)
  # UNUSED:
  # UNUSED:           content_type =
  # UNUSED:             Alternera.ContentTypeDetector.detect_content_type(redacted_headers, redacted_body)
  # UNUSED:
  # UNUSED:           Alternera.BodyStorage.store_body(
  # UNUSED:             redacted_body,
  # UNUSED:             content_type,
  # UNUSED:             record_id,
  # UNUSED:             redacted_headers
  # UNUSED:           )
  # UNUSED:
  # UNUSED:         other ->
  # UNUSED:           # Convert other types to string
  # UNUSED:           body_string = inspect(other)
  # UNUSED:           Alternera.BodyStorage.store_body(body_string, "text/plain", record_id, %{})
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
  # UNUSED:           Alternera.PubSub,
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
  # UNUSED:           Alternera.BodyStorage.store_body(body_to_store, content_type_to_store, record_id, %{})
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
  # UNUSED:         case Alternera.Proxy.ProxyResponse.create(attrs) do
  # UNUSED:           {:ok, response} ->
  # UNUSED:             Logger.debug("Failed response recorded successfully: #{response.id}")
  # UNUSED:
  # UNUSED:             # Broadcast the failed response with request data to update the UI
  # UNUSED:             Phoenix.PubSub.broadcast(
  # UNUSED:               Alternera.PubSub,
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
  # UNUSED:         redacted_headers = Alternera.DataRedactor.redact_headers(normalized_headers)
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
  # UNUSED:               redacted_body = Alternera.DataRedactor.redact_body(body)
  # UNUSED:
  # UNUSED:               content_type =
  # UNUSED:                 Alternera.ContentTypeDetector.detect_content_type(
  # UNUSED:                   redacted_headers,
  # UNUSED:                   redacted_body
  # UNUSED:                 )
  # UNUSED:
  # UNUSED:               Alternera.BodyStorage.store_body(
  # UNUSED:                 redacted_body,
  # UNUSED:                 content_type,
  # UNUSED:                 record_id,
  # UNUSED:                 redacted_headers
  # UNUSED:               )
  # UNUSED:
  # UNUSED:             body when is_map(body) or is_list(body) ->
  # UNUSED:               json_body = Jason.encode!(body)
  # UNUSED:               # Apply redaction to JSON body
  # UNUSED:               redacted_json = Alternera.DataRedactor.redact_body(json_body)
  # UNUSED:               Alternera.BodyStorage.store_body(redacted_json, "application/json", record_id, %{})
  # UNUSED:
  # UNUSED:             body ->
  # UNUSED:               body_string = to_string(body)
  # UNUSED:               # Apply redaction to string body
  # UNUSED:               redacted_string = Alternera.DataRedactor.redact_body(body_string)
  # UNUSED:               Alternera.BodyStorage.store_body(redacted_string, "text/plain", record_id, %{})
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
  # UNUSED:         case Alternera.Proxy.ProxyResponse.create(attrs) do
  # UNUSED:           {:ok, response} ->
  # UNUSED:             Logger.debug("Response recorded successfully: #{response.id}")
  # UNUSED:
  # UNUSED:             # Broadcast the response with request data to avoid database queries
  # UNUSED:             Phoenix.PubSub.broadcast(
  # UNUSED:               Alternera.PubSub,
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
end
