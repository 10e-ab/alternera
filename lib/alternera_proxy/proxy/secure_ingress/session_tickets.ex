defmodule AlterneraProxy.Proxy.SecureIngress.SessionTickets do
  @moduledoc """
  TLS 1.3 session-ticket resumption for the secure forward-proxy ingress
  (feature 029 rider).

  ## Why this module exists

  The tunnel-facing ingress terminates one TLS+mTLS connection per relayed
  client connection, so under connection churn every dial pays a full TLS 1.3
  key exchange plus an RSA-2048 client-certificate signature. OTP's
  `session_tickets: :stateless_with_cert` removes both on resumed
  connections while preserving the client certificate: the leaf is encoded
  into the self-encrypted ticket, and on a resumed handshake OTP restores it
  into the session so `:ssl.peercert/1` returns it exactly as on a full
  handshake (verified on OTP 29: `tls_server_connection_1_3:
  maybe_store_peer_cert/2`). The fingerprint auth path therefore needs NO
  changes — including revocation: `ProxyClientCertStore.match/1` re-runs on
  every connection, resumed or not, so a deactivated registration is refused
  even by a client holding a still-valid ticket (FR-011's new-connections
  rule is ticket-proof by construction).

  ## Why the plain `:ssl.handshake/3` cannot do this

  The ingress upgrades an accepted `:gen_tcp` socket (first-byte protocol
  detection on the shared port), and OTP's TCP→SSL upgrade path
  (`tls_socket:upgrade/4`) creates only a `session_id_tracker` — never the
  `session_tickets_tracker` that holds the stateless-ticket encryption seed
  and issues/decrypts tickets. Ticket calls against the missing tracker
  degrade to no-ops (`tls_server_session_ticket:new/use` map a `noproc` to
  "no ticket"), so enabling any ticket mode through `:ssl.handshake/3` is a
  SILENT no-op — verified empirically on OTP 29.0.3. This is the same
  limitation `Connect.perform_ssl_handshake/9` documents for the MITM leg.

  ## What we do instead

  Replicate `tls_socket:upgrade(server, ...)` (a ~15-line function) with one
  change: a `tls_server_session_ticket` tracker — started once per listener
  against the front-door LISTEN socket, so its lifecycle and the ticket seed
  span all connections — is injected into the connection's tracker list. All
  functions used are exported (though internal/undocumented) OTP `ssl`
  functions, pinned by `SessionTicketsOtpShapeTest` (plain `mix test`, so CI
  sees drift) and the integration suite; any shape drift on a future OTP
  falls back to the plain no-resumption handshake with one warning, latching
  resumption off until the next listener start — never an outage.

  ## Scope and decisions

    * Secure-ingress listener ONLY. The plain-CONNECT/MITM inner handshakes
      keep `session_tickets: :disabled`.
    * Anti-replay is deliberately NOT enabled: the ingress never enables
      TLS 1.3 early data (0-RTT), which is the only thing ticket replay can
      actually replay — a replayed ClientHello cannot complete a handshake
      without the PSK-derived keys, and every completed connection still
      passes per-connection fingerprint auth.
    * Ticket lifetime is OTP's default (2h, `ssl` app env
      `server_session_ticket_lifetime`). Lifetime does not interact with
      revocation (see above), only with how long a client can skip the
      expensive handshake.
    * The tracker seed is per-tracker random state: a listener restart makes
      outstanding tickets undecryptable and clients transparently fall back
      to a full handshake.
  """

  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.SecureIngress

  # listen_socket => tracker pid. A map, not a single slot: a node can run
  # several HttpProxyServer instances at once (the shutdown test starts
  # extras), and a single key would let the second listener's tracker
  # clobber — and its shutdown orphan — the first listener's resumption.
  @trackers_key {__MODULE__, :trackers}
  # Latched to true on the first handshake-path fallback; cleared by the
  # next init_tracker. See fall_back/1.
  @fallback_latch_key {__MODULE__, :fallback_latched}

  ## ── config ─────────────────────────────────────────────────────────

  @doc "Resumption enabled? (`:secure_ingress` config, default true)."
  def enabled? do
    Keyword.get(SecureIngress.config(), :session_resumption, true)
  end

  ## ── tracker lifecycle ──────────────────────────────────────────────

  @doc """
  Start the per-listener ticket tracker, called once from the listener's
  init with the listen socket. The tracker lives under OTP ssl's own
  `tls_server_session_ticket_sup` and monitors the listen socket — it dies
  with the listener and is restarted by the next init. Never raises; on any
  failure the ingress simply runs without resumption.
  """
  def init_tracker(listen_socket) do
    prune_dead_trackers()
    :persistent_term.erase(@fallback_latch_key)

    if enabled?() and Licensing.feature_enabled_at_boot?(:secure_ingress) do
      start_tracker(listen_socket)
    else
      :ok
    end
  catch
    # "Never raises" has to hold against every class: the config/licensing
    # reads can raise (a partial boot snapshot), and start_child EXITS when
    # ssl's supervisor tree is down — an escape from the listener's init
    # would cascade through Proxy.Supervisor (:rest_for_one) and take the
    # whole proxy down over an optimization.
    kind, reason ->
      Logger.error(
        "[SecureIngress] session-ticket tracker init raised: " <>
          "#{inspect({kind, reason})} — TLS works, but without session resumption"
      )

      :ok
  end

  defp start_tracker(listen_socket) do
    # Args mirror tls_socket:listen/3's tracker start: mode, lifetime and
    # store size from ssl's own config, max_early_data 0 (never enabled
    # here), anti-replay off (see moduledoc), random per-boot seed.
    case :tls_server_session_ticket_sup.start_child([
           listen_socket,
           :stateless_with_cert,
           :ssl_config.get_ticket_lifetime(),
           :ssl_config.get_ticket_store_size(),
           0,
           :undefined,
           :undefined
         ]) do
      {:ok, tracker} ->
        register_tracker(listen_socket, tracker)

        Logger.info(
          "[SecureIngress] TLS 1.3 session resumption enabled " <>
            "(stateless tickets with client-cert retention)"
        )

        :ok

      {:error, reason} ->
        Logger.error(
          "[SecureIngress] could not start the session-ticket tracker: " <>
            "#{inspect(reason)} — TLS works, but without session resumption"
        )

        :ok
    end
  end

  defp register_tracker(listen_socket, tracker) do
    trackers = :persistent_term.get(@trackers_key, %{})
    :persistent_term.put(@trackers_key, Map.put(trackers, listen_socket, tracker))
  end

  defp prune_dead_trackers do
    trackers = :persistent_term.get(@trackers_key, %{})
    live = Map.filter(trackers, fn {_socket, pid} -> Process.alive?(pid) end)

    if map_size(live) != map_size(trackers) do
      :persistent_term.put(@trackers_key, live)
    end

    :ok
  end

  # The tracker for the next handshake: any live one. Stateless tickets are
  # self-encrypted with the tracker's seed, so which listener registered it
  # does not matter — the listen socket only scopes the tracker's LIFETIME
  # (it monitors the socket and dies with it), which is exactly why liveness
  # is the selection filter here.
  #
  # The liveness check is best-effort selection, not a safety guarantee: a
  # tracker can still die between this check and the ticket call inside the
  # handshake (a listener shutdown closes the listen socket it monitors).
  # OTP degrades a dead-tracker call to "no ticket" only for exit reason
  # :noproc; an in-flight call in that shutdown window exits {:normal, _}
  # and takes its one connection down. Accepted: that connection was being
  # drained by the same shutdown anyway.
  defp tracker do
    if :persistent_term.get(@fallback_latch_key, false) do
      nil
    else
      @trackers_key
      |> :persistent_term.get(%{})
      |> Enum.find_value(fn {_socket, pid} -> Process.alive?(pid) and pid end)
    end
  end

  @doc false
  # Has a failure switched resumption off until the next listener start?
  @spec fallback_latched?() :: boolean()
  def fallback_latched?, do: :persistent_term.get(@fallback_latch_key, false)

  ## ── handshake ──────────────────────────────────────────────────────

  @doc """
  Server-side TLS handshake on an accepted TCP socket, with session-ticket
  resumption when the tracker is available — otherwise exactly
  `:ssl.handshake(socket, ssl_opts ++ [session_tickets: :disabled], timeout)`.

  `ssl_opts` must NOT contain `:session_tickets`; this module owns that
  option. Returns `{:ok, ssl_socket} | {:error, reason}` with `:ssl.handshake/3`
  semantics either way.
  """
  def handshake(tcp_socket, ssl_opts, timeout) do
    case tracker() do
      nil ->
        plain_handshake(tcp_socket, ssl_opts, timeout)

      tracker_pid ->
        handshake_with_tickets(tcp_socket, ssl_opts, timeout, tracker_pid)
    end
  end

  defp plain_handshake(tcp_socket, ssl_opts, timeout) do
    :ssl.handshake(tcp_socket, [{:session_tickets, :disabled} | ssl_opts], timeout)
  end

  # Replica of OTP's tls_socket:upgrade(server, Socket, Config, Timeout)
  # with the ticket tracker injected, split at the point of no return:
  # everything in prepare_connection/3 happens while the socket is still
  # ours and falls back to the plain handshake on any failure; once
  # start_connection_fsm/1 is entered the socket belongs to an ssl
  # connection process and failures are hard connection errors with
  # `:ssl.handshake/3` semantics (the caller closes the socket).
  defp handshake_with_tickets(tcp_socket, ssl_opts, timeout, tracker_pid) do
    case prepare_connection(tcp_socket, ssl_opts, tracker_pid) do
      {:ok, start_args} ->
        case start_connection_fsm(start_args) do
          {:ok, ssl_socket} -> :ssl_gen_statem.handshake(ssl_socket, timeout)
          {:error, _} = error -> error
        end

      :fallback ->
        plain_handshake(tcp_socket, ssl_opts, timeout)
    end
  end

  # The pre-start stages of the upgrade: option processing, the emulated
  # socket options (tls_socket:internal_inet_values/1 — exactly what the
  # plain handshake would apply), port lookup, session-id tracker. The
  # socket has not been handed to any ssl process yet, so every failure —
  # error return, throw or exit — safely degrades to the plain handshake.
  defp prepare_connection(tcp_socket, ssl_opts, tracker_pid) do
    opts = [{:session_tickets, :stateless_with_cert} | ssl_opts]

    with {:ok, config} <- :ssl_config.handle_options(tcp_socket, opts, :server, :undefined),
         {:config, ssl_opts_map, _inet_user, em_opts, _trackers, _inet_ssl, cb_info, _cb, _tab} <-
           config,
         transport = elem(cb_info, 0),
         :ok <-
           :tls_socket.setopts(transport, tcp_socket, :tls_socket.internal_inet_values(transport)),
         {:ok, port} <- :tls_socket.port(transport, tcp_socket),
         {:ok, session_id_handle} <- :ssl_upgrade_server_session_cache_sup.start_child(:normal) do
      trackers = [
        {:session_tickets_tracker, tracker_pid},
        {:session_id_tracker, session_id_handle}
      ]

      {:ok,
       %{
         port: port,
         socket: tcp_socket,
         ssl_opts: ssl_opts_map,
         em_opts: em_opts,
         trackers: trackers,
         cb_info: cb_info
       }}
    else
      # Setup-stage failures (setopts/port/tracker start) are
      # resumption-only problems, not handshake verdicts — surfacing them
      # as handshake errors would refuse every ingress TLS connection.
      {:error, _} = error ->
        setup_failed(tcp_socket, {:setup, error})

      unexpected ->
        setup_failed(tcp_socket, {:unexpected_shape, unexpected})
    end
  catch
    # ssl option validation THROWS {:error, reason} (ssl.erl handshake/3
    # catches exactly this shape) — a real problem with the options built
    # by do_handshake, not OTP drift; fallback_message/1 keeps the two
    # apart. A dead ssl supervisor exits; the generic clause covers it.
    :throw, {:error, reason} ->
      setup_failed(tcp_socket, {:ssl_options, reason})

    kind, reason ->
      setup_failed(tcp_socket, {kind, reason})
  end

  # Past the point of no return: tls_gen_connection:start_fsm/6 spawns the
  # connection tree — which takes over the socket — on its FIRST line and
  # hands control back only at the end. Falling back after entering it
  # would start a second ssl connection on the same fd while the first sat
  # orphaned in a no-timeout receive, so a crash here is a hard connection
  # error instead.
  defp start_connection_fsm(args) do
    :tls_gen_connection.start_fsm(
      args.port,
      args.socket,
      {args.ssl_opts, args.em_opts, args.trackers},
      self(),
      args.cb_info,
      :infinity
    )
  catch
    kind, reason ->
      Logger.error(
        "[SecureIngress] resumption connection start crashed after the socket " <>
          "was handed over (#{inspect({kind, reason})}) — refusing this connection"
      )

      {:error, {:resumption_start_fsm, {kind, reason}}}
  end

  # One loud line, then latch resumption off until the next listener init:
  # the failure would repeat identically on every connection, and probing
  # again means running ssl option processing twice per connection forever.
  # The latch write doubles as the log throttle — concurrent handlers can
  # race it into a few duplicate lines once, never a sustained burst.
  # Whose failure was it? Every preparation step touches the socket
  # (`:ssl_config.handle_options/4` reads its options and raises a badmatch
  # when it cannot), so a socket closed under the handshake fails one of
  # them, and the handshake pool's fair-share reclaim closes a pending
  # socket in exactly this window. A socket that no longer answers owns the
  # failure: this connection alone takes the plain handshake (which fails on
  # the same socket, and that is what the caller reports) and resumption
  # stays on for the others. Only a failure on a socket that still answers
  # is evidence about the node, and sets the latch.
  defp setup_failed(tcp_socket, detail) do
    case socket_error(tcp_socket) do
      nil ->
        fall_back(detail)

      reason ->
        # Debug, not warning: clients filling the handshake pool produce it
        # at will, and the plain handshake's failure is logged by the caller.
        Logger.debug(
          "[SecureIngress] socket unusable before the resumption handshake " <>
            "(#{inspect(reason)}) — plain handshake for this connection"
        )

        :fallback
    end
  end

  defp socket_error(tcp_socket) do
    case :inet.port(tcp_socket) do
      {:ok, _port} -> nil
      {:error, reason} -> reason
    end
  catch
    # Not a socket `:inet` can ask: no evidence that it is gone.
    _kind, _reason -> nil
  end

  defp fall_back(detail) do
    unless :persistent_term.get(@fallback_latch_key, false) do
      :persistent_term.put(@fallback_latch_key, true)
      Logger.warning(fallback_message(detail))
    end

    :fallback
  end

  defp fallback_message({:ssl_options, reason}) do
    "[SecureIngress] ssl rejected the options for the resumption handshake " <>
      "(#{inspect(reason)}) — falling back to full handshakes until the next " <>
      "listener restart"
  end

  defp fallback_message(detail) do
    "[SecureIngress] session-resumption handshake path failed (#{inspect(detail)}) — " <>
      "falling back to full handshakes until the next listener restart. " <>
      "Likely an OTP upgrade changed ssl internals; resumption needs re-verification."
  end
end
