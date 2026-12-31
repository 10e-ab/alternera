defmodule Alternera.ReverseProxy.Listener do
  @moduledoc """
  Reverse-proxy listeners (feature 026, T020 plain + T024 TLS).

  One module, started twice under `Alternera.ReverseProxy.Supervisor`
  with `mode: :plain` and `mode: :tls`. The listen socket is opened in
  `init/1`, so both ports are BOUND by the time `Supervisor.start_link/2`
  returns (the listener contract the integration test helper relies on);
  accept workers spin up in `handle_continue`.

  ## Plain listener (`mode: :plain`)

  Accept → hand the raw socket to `Ingress.handle_plain/2`, which reads the
  request head and routes by Host (contracts/ingress_behavior.md).

  ## The client's address

  With `proxy_protocol: true` under `config :alternera, :reverse_proxy`
  (`ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL`, off by default) both listeners
  read a PROXY protocol v1 header off the raw socket in the handler process,
  before the TLS handshake and before the per-address limit, and take its
  source as the client's address (`resolve_client_ip/2`). It is a setting
  apart from the forward port's `PROXY_PROTOCOL_ENABLED`, because the header
  is believed from whoever sends it: an installation whose balancer fronts
  the forward port alone must not begin to believe the reverse ports' clients.
  The address then goes with the connection, to the ingress as `client_ip`;
  nothing after this module asks the socket for it.

  ## TLS listener (`mode: :tls`)

  Accept → paused handshake (`:ssl.handshake/3` with `handshake: :hello`):
  the handshake stops after the ClientHello, the SNI is read from the hello
  extensions in the handler process, and the site is resolved via
  `SiteCache.match/1`:

    * match with a certificate → `:ssl.handshake_continue/3` with that
      site's certificate and key as DER (`SiteCache.cert_options/2`) and
      `alpn_preferred_protocols: ["h2", "http/1.1"]`;
    * no match / absent SNI / site without certificate →
      `:ssl.handshake_cancel/1` — the handshake aborts with a fatal alert
      and **no certificate is ever served**, with no existence distinction
      (FR-004; no default certificate in v1).

  A one-shot `:ssl.handshake/3` with only an `sni_fun` cannot implement
  this: OTP requires a certificate in the base server options and fails
  with `{:options, {:certs_keys, :cert_and_key_required}}` before reading
  the ClientHello (verified empirically).

  A client certificate is requested only for a site whose
  `client_certificate` is `:optional` or `:required`: the continue options
  then verify the client's chain against the site's client CA bundle, and
  `:required` refuses a client that sends none. A site set to `:off` asks
  for none (no `verify`/CA options at all). A verified certificate's
  identity (`SSL.ClientIdentity`) goes to the ingress in the TLS metadata
  as `:client_cert`.

  A site that signs clients in with a client certificate (`sign_in`
  optional or required, `:client_certificate` in `sign_in_methods`) and has
  no bundle of its own asks for one too, with the forward door's options
  (`SecureIngress`): no certificate authorities named, no chain validation.
  A client that sends none still connects; the site's policy decides what
  its requests get. Either way the presented certificate goes to the
  ingress as `:client_certificate_der`, matched by fingerprint per request
  (`Proxy.ReverseSignIn`). Every other site requests none (FR-017).

  The paused handshake goes through `SecureIngress.SessionTickets`, which
  gives the connection a TLS 1.3 session-ticket tracker (OTP starts none
  for a socket it upgrades). Each site has a tracker, and so a ticket key,
  of its own: a ticket resumes only at the site that issued it. The tracker
  has to be on the connection before `:ssl` reads the hello, so the handler
  first reads the server name off the socket itself
  (`SessionTickets.peek_server_name/2`, which puts the bytes back). A site
  that asks for a client certificate does not resume at all, because a
  resumed handshake exchanges no certificate: it gets no tracker, passes
  `session_tickets: :disabled` at the continue, and reuses no TLS 1.2
  session either (`reuse_sessions: false` in the hello's options, turned
  back on at the continue for the other sites only).

  The SNI-matched site is pinned for FR-003 by construction — the entry
  resolved at hello time is handed directly to the ingress. Post-handshake,
  `:ssl.negotiated_protocol/1` picks the entry point: `"h2"` →
  `Ingress.handle_h2/3`, anything else → `Ingress.handle_h1_tls/3`.

  All refusals are logged with context (FR-027); TLS key material is never
  logged.
  """

  use GenServer

  require Logger

  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.ProxyProtocol
  alias Alternera.Proxy.SecureIngress.SessionTickets
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.TlsInfoExtractor
  alias Alternera.ReverseProxy.Ingress
  alias Alternera.SSL.ClientIdentity
  alias Alternera.SSL.KeyExchange
  alias Alternera.SSL.KeyExchangePolicy
  alias Alternera.SSL.TLSConfig

  @handshake_timeout_ms 10_000
  # How often the ticket trackers of sites no longer served are dropped.
  @ticket_tracker_prune_ms :timer.minutes(10)
  @accept_timeout_ms 5_000
  # How long the first bytes of a connection are waited for when they may be a
  # PROXY protocol header. A balancer sends it with the connection; the wait
  # is for a lost packet. A client that says nothing for this long goes on
  # under the socket's own address, into the waits it would have met anyway.
  @proxy_header_timeout_ms 5_000

  # ── Supervision API ──────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: name(Keyword.fetch!(opts, :mode)))
  end

  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :mode)},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  defp name(:plain), do: __MODULE__.Plain
  defp name(:tls), do: __MODULE__.TLS

  # ── GenServer callbacks ──────────────────────────────────────────────

  @impl true
  def init(opts) do
    mode = Keyword.fetch!(opts, :mode)
    port = Keyword.fetch!(opts, :port)
    accept_workers = Keyword.get(opts, :accept_workers, 4)

    listen_opts = [
      :binary,
      {:ip, {0, 0, 0, 0}},
      active: false,
      reuseaddr: true,
      packet: :raw,
      backlog: 128,
      nodelay: true,
      keepalive: true
    ]

    case :gen_tcp.listen(port, listen_opts) do
      {:ok, listen_socket} ->
        actual_port =
          case :inet.port(listen_socket) do
            {:ok, p} -> p
            _ -> port
          end

        Logger.info(
          "[ReverseProxy.Listener] #{mode} listener bound on port #{actual_port} " <>
            "(#{accept_workers} accept workers)"
        )

        # TLS 1.3 session tickets need a tracker that lives as long as this
        # listen socket; OTP starts none for a socket it did not open.
        # Never raises: without it every handshake is a full one.
        # The table of per-site trackers is owned by this process.
        if mode == :tls do
          SessionTickets.init_reverse_tracker(listen_socket)
          schedule_ticket_tracker_prune()
        end

        state = %{
          mode: mode,
          port: actual_port,
          listen_socket: listen_socket,
          accept_workers: accept_workers
        }

        {:ok, state, {:continue, :start_accepting}}

      {:error, reason} ->
        Logger.error(
          "[ReverseProxy.Listener] failed to bind #{mode} listener on port #{port}: " <>
            inspect(reason)
        )

        {:stop, {:listen_failed, mode, port, reason}}
    end
  end

  @impl true
  def handle_continue(:start_accepting, state) do
    # Workers are spawn_linked: a crashed worker takes this listener down
    # and the supervisor restarts it (rebinding via reuseaddr). Workers
    # exit :normal when the listen socket closes (graceful shutdown).
    for worker_id <- 1..state.accept_workers do
      spawn_link(fn -> accept_loop(state.listen_socket, state.mode, worker_id) end)
    end

    {:noreply, state}
  end

  # A site's ticket tracker is started on its first connection; one whose
  # site was deleted or switched off since goes here.
  @impl true
  def handle_info(:prune_ticket_trackers, state) do
    SessionTickets.prune_site_trackers(state.listen_socket, &SiteCache.served_site?/1)
    schedule_ticket_tracker_prune()
    {:noreply, state}
  end

  # Nothing else is sent to the listener; said, as the default callback
  # this clause replaces says it.
  def handle_info(message, state) do
    Logger.warning(
      "[ReverseProxy.Listener] #{state.mode} listener got an unexpected message: " <>
        inspect(message)
    )

    {:noreply, state}
  end

  defp schedule_ticket_tracker_prune,
    do: Process.send_after(self(), :prune_ticket_trackers, @ticket_tracker_prune_ms)

  # ── Accept loop ──────────────────────────────────────────────────────

  defp accept_loop(listen_socket, mode, worker_id) do
    case :gen_tcp.accept(listen_socket, @accept_timeout_ms) do
      {:ok, socket} ->
        start_handler(socket, mode, worker_id, listen_socket)
        accept_loop(listen_socket, mode, worker_id)

      {:error, :timeout} ->
        accept_loop(listen_socket, mode, worker_id)

      {:error, :closed} ->
        # Listen socket closed — listener shutting down.
        :ok

      # A client that reset before it was accepted (`:einval` on macOS); see
      # `AcceptWorker`.
      {:error, reason} when reason in [:econnaborted, :einval] ->
        accept_loop(listen_socket, mode, worker_id)

      {:error, :emfile} ->
        Logger.error(
          "[ReverseProxy.Listener #{mode}/#{worker_id}] too many open files, backing off"
        )

        Process.sleep(1_000)
        accept_loop(listen_socket, mode, worker_id)

      {:error, reason} ->
        Logger.error(
          "[ReverseProxy.Listener #{mode}/#{worker_id}] accept error: #{inspect(reason)}"
        )

        Process.sleep(100)
        accept_loop(listen_socket, mode, worker_id)
    end
  end

  defp start_handler(socket, mode, worker_id, listen_socket) do
    # Feature 033: front-door volume. Counted at accept, BEFORE admission —
    # "connections accepted" and "connections refused" must add up, so a
    # rejection can never make the arrival invisible.
    emit_reverse(:accept, %{count: 1}, %{mode: mode})

    # Resolve the peer IP up front (this accept process still owns the socket)
    # so admission rejections and their logs carry the client identity. The
    # client's own address may differ (`admit/4`).
    peer_ip = ProxyHelpers.get_client_ip(socket)
    conn_id = :erlang.unique_integer([:positive])

    handler =
      spawn(fn ->
        receive do
          :socket_ready -> :ok
        after
          @handshake_timeout_ms -> exit(:normal)
        end

        Logger.metadata(con_id: conn_id)

        # Admission control BEFORE any handshake/head-read work, mirroring the
        # forward proxy (accept_worker.ex): a global overload cap then a per-IP
        # flood cap. Without this, connections that never resolve to a site (bad
        # SNI, unknown Host, slow-loris) are unmetered on the public :8080/:8443
        # listeners — only claim_tenant_slot (post-match, in Ingress) gated them.
        #
        # Both slots are monitored on THIS handler pid (request_admission
        # monitors its caller; request_admission_for_ip is passed self()), so a
        # crash / external kill auto-releases them; the `after` releases promptly
        # on the normal AND :hijacked paths — a hijacked WS relay is a separate
        # process, so releasing the handler's admission slots when it exits is
        # correct and matches how the tenant slot is already released.
        case admit(socket, mode, worker_id, peer_ip) do
          {:ok, token, client_ip} ->
            # Register for the CONNECTION lifetime so max_total_connections
            # (checked via ConnectionTracker.count) is the binding cap for
            # steady-state reverse connections. The handshake token is only the
            # small transient-phase cap (max_pending_handshakes, default 1000)
            # and is released as soon as the handshake/routing phase completes
            # (see below), NOT held for the whole connection — otherwise the
            # ingress would collapse to that cap. Mirrors the forward
            # proxy (accept_worker registers + http_proxy_server releases the
            # token right after protocol detection).
            ConnectionTracker.register(conn_id, self())

            try do
              case mode do
                :plain ->
                  # No TLS handshake; the transient phase ends as we hand to the
                  # ingress head-reader (bounded by its own deadline + the per-IP
                  # and total caps).
                  ConnectionAdmission.complete_handshake(token)
                  Ingress.handle_plain(socket, client_ip)

                :tls ->
                  # Releases the token right after the TLS handshake completes,
                  # before the long-lived codec dispatch.
                  handle_tls_connection(socket, token, client_ip, listen_socket)
              end
            rescue
              e ->
                Logger.error(
                  "[ReverseProxy.Listener #{mode}] handler crashed: " <>
                    Exception.format(:error, e, __STACKTRACE__)
                )

                safe_close(socket)
            after
              # Idempotent safety net: release the token if a pre-dispatch path
              # (refused SNI, handshake error) didn't reach the release above.
              # The per-IP slot and tracker registration release on handler exit.
              ConnectionAdmission.release_handshake(token)
              ConnectionAdmission.release_ip_slot(client_ip, self())
              ConnectionTracker.unregister(conn_id)
            end

          :rejected ->
            :ok
        end
      end)

    case :gen_tcp.controlling_process(socket, handler) do
      :ok ->
        send(handler, :socket_ready)

      {:error, reason} ->
        Logger.error(
          "[ReverseProxy.Listener #{mode}/#{worker_id}] failed to transfer socket " <>
            "ownership: #{inspect(reason)}"
        )

        safe_close(socket)
    end
  end

  # Pre-handshake admission (mirrors the forward accept_worker): global
  # overload cap, then the client's address, then its per-IP flood cap.
  # Returns `{:ok, token, client_ip}` to proceed (the caller must release the
  # token AND the IP slot when done), or `:rejected` (already logged + socket
  # closed). Rejections happen on a raw socket before any handshake, so there
  # is no HTTP response to send — just close, same as accept_worker.
  defp admit(socket, mode, worker_id, peer_ip) do
    with {:ok, token} <- take_token(socket, mode, worker_id, peer_ip),
         {:ok, token, client_ip} <- identify_client(socket, mode, worker_id, peer_ip, token),
         :ok <- take_ip_slot(socket, mode, worker_id, client_ip, token) do
      {:ok, token, client_ip}
    end
  end

  defp take_token(socket, mode, worker_id, address) do
    case ConnectionAdmission.request_admission(address, socket) do
      {:ok, token} ->
        {:ok, token}

      {:error, :overloaded} ->
        Logger.warning(
          "[ReverseProxy.Listener #{mode}/#{worker_id}] system overloaded " <>
            "(client=#{address}) — closing"
        )

        refuse_admission(socket, mode, :overloaded)
    end
  end

  # The header is read holding a token under the peer's address, so that the
  # connections waiting for one are bounded. The token is then exchanged for
  # one under the client's: tokens are shared out per address, and one client
  # that opens connections and says nothing would otherwise use up the share
  # of everyone behind the same balancer.
  defp identify_client(socket, mode, worker_id, peer_ip, token) do
    case resolve_client_ip(socket, peer_ip) do
      {:ok, ^peer_ip} ->
        {:ok, token, peer_ip}

      {:ok, client_ip} ->
        # Synchronous: the socket has one token at a time.
        ConnectionAdmission.complete_handshake(token)

        with {:ok, token} <- take_token(socket, mode, worker_id, client_ip),
             do: {:ok, token, client_ip}

      {:error, :invalid_proxy_header} ->
        Logger.warning(
          "[ReverseProxy.Listener #{mode}/#{worker_id}] malformed PROXY protocol header " <>
            "(peer=#{peer_ip}) — closing"
        )

        ConnectionAdmission.release_handshake(token)
        refuse_admission(socket, mode, :invalid_proxy_header)
    end
  end

  # The source a PROXY protocol header names, or the peer's address: with the
  # setting off, for a connection that starts with no header (this node's own
  # requests to its reverse ports send none), and for one whose header names
  # no client. A malformed header has no such fallback: part of what the
  # client sent went with it, and the balancer would be taken for the client.
  defp resolve_client_ip(socket, peer_ip) do
    if proxy_protocol?() do
      case ProxyProtocol.read_header(socket, @proxy_header_timeout_ms) do
        {:ok, :unknown} -> {:ok, peer_ip}
        {:ok, client_ip} -> {:ok, client_ip}
        {:error, :no_proxy_header} -> {:ok, peer_ip}
        {:error, :invalid_proxy_header} = error -> error
      end
    else
      {:ok, peer_ip}
    end
  end

  defp proxy_protocol? do
    :alternera
    |> Application.get_env(:reverse_proxy, [])
    |> Keyword.get(:proxy_protocol, false)
  end

  defp take_ip_slot(socket, mode, worker_id, client_ip, token) do
    case ConnectionAdmission.request_admission_for_ip(client_ip, self()) do
      :ok ->
        :ok

      {:error, :ip_limit_exceeded} ->
        Logger.warning(
          "[ReverseProxy.Listener #{mode}/#{worker_id}] per-IP connection limit " <>
            "exceeded (client=#{client_ip}) — closing"
        )

        ConnectionAdmission.release_handshake(token)
        refuse_admission(socket, mode, :ip_limit)
    end
  end

  defp refuse_admission(socket, mode, reason) do
    emit_reverse(:handshake_refused, %{count: 1}, %{reason: reason, mode: mode})
    safe_close(socket)
    :rejected
  end

  # ── TLS handshake (T024) ─────────────────────────────────────────────

  # Paused handshake: OTP's `:ssl` REQUIRES a certificate in the base
  # server options when doing a one-shot `:ssl.handshake/3` — even with an
  # `sni_fun` — failing with `{:options, {:certs_keys,
  # :cert_and_key_required}}` before reading the ClientHello (verified
  # empirically). So instead we pause at the hello (`handshake: :hello`),
  # read the SNI from the ClientHello extensions in THIS handler process,
  # resolve the site, and either `handshake_continue/3` with that site's
  # certificate or `handshake_cancel/1` (fatal user_canceled alert — no
  # certificate is ever served, and unknown / site-disabled /
  # tenant-disabled / absent SNI are indistinguishable, FR-004). This also pins the
  # SNI-matched site naturally: the entry resolved here is passed straight
  # to the ingress for FR-003 Host-vs-SNI comparison.
  defp handle_tls_connection(tcp_socket, token, client_ip, listen_socket) do
    # `reuse_sessions: false`: a TLS 1.2 session is resumed only where the
    # continue says so (`session_reuse_options/2`). OTP switches reuse off
    # by itself for a server that verifies its clients, but it decides that
    # here, before the site and its `verify` are known.
    hello_opts = [handshake: :hello, mode: :binary, active: false, reuse_sessions: false]

    # Feature 033: the handshake span starts at the paused hello, so the
    # measured duration covers SNI resolution + certificate decoding +
    # the crypto — everything an operator would call "TLS setup cost".
    started_us = System.monotonic_time(:microsecond)
    conn = %{token: token, client_ip: client_ip, started_us: started_us}

    # Through SessionTickets so the connection carries its site's ticket
    # tracker (OTP's own upgrade starts none). What needs no site is done
    # first, while the client is still making its hello.
    prepared = SessionTickets.prepare_hello(tcp_socket, hello_opts, listen_socket)

    with {:ok, ticket_site} <- ticket_site(tcp_socket, listen_socket, prepared),
         # Whatever reading the server name took comes off the handshake's time.
         elapsed_ms = div(System.monotonic_time(:microsecond) - started_us, 1_000),
         timeout = max(@handshake_timeout_ms - elapsed_ms, 1),
         # `tickets` says whether the connection got a tracker.
         {:ok, hello_socket, extensions, tickets} <-
           SessionTickets.handshake_hello(
             tcp_socket,
             hello_opts,
             timeout,
             prepared,
             ticket_site
           ) do
      continue_from_hello(hello_socket, extensions, {tickets, ticket_site}, conn)
    else
      {:error, reason} ->
        Logger.warning("[ReverseProxy.Listener] TLS hello failed: #{inspect(reason)}")

        emit_reverse(:handshake_refused, %{count: 1}, %{reason: :hello_failed, mode: :tls})
        safe_close(tcp_socket)
    end
  end

  # The site whose ticket tracker the connection gets, as `{listen_socket,
  # site_id}`: a tracker's key encrypts its tickets, so one per site keeps a
  # ticket on the site that issued it. The tracker goes onto the connection
  # before `:ssl` reads the hello, hence the read of the server name here.
  # Nil, and a connection without tickets, for a name that matches no site
  # or cannot be read, and with resumption off (nothing is read then).
  defp ticket_site(_tcp_socket, _listen_socket, :plain), do: {:ok, nil}

  # Nil too for a site that asks for a client certificate: it never
  # resumes, so it needs no tracker.
  defp ticket_site(tcp_socket, listen_socket, {:prepared, _connection}) do
    with {:ok, name} when is_binary(name) <-
           SessionTickets.peek_server_name(tcp_socket, @handshake_timeout_ms),
         {:ok, entry} <- SiteCache.match(name),
         false <- asks_client_certificate?(entry) do
      {:ok, {listen_socket, entry.site_id}}
    else
      {:error, reason} -> {:error, reason}
      _no_name_or_no_site -> {:ok, nil}
    end
  end

  # `conn` is what the connection brought to the handshake: its admission
  # token, its client's address and when the handshake began.
  defp continue_from_hello(hello_socket, extensions, {tickets, ticket_site}, conn) do
    sni = extension_sni(extensions)

    case SiteCache.match(sni) do
      {:ok, entry} ->
        # The hello's groups say whether the client could have done a
        # post-quantum key exchange; only this door pauses at the hello.
        offered_pq = KeyExchange.offers_post_quantum?(extensions[:elliptic_curves])

        mode =
          KeyExchangePolicy.site_mode(
            entry.tenant_id,
            entry,
            SiteCache.Matcher.normalize(sni)
          )

        if KeyExchangePolicy.refuse_client_hello?(mode, offered_pq) do
          refuse_classical_client(hello_socket, entry, sni)
        else
          policy_opts =
            KeyExchangePolicy.server_ssl_options(
              mode,
              KeyExchangePolicy.minimum_tls(entry.tenant_id)
            )

          continue_handshake(
            hello_socket,
            entry,
            sni,
            {offered_pq, mode},
            conn,
            {policy_opts, site_tickets(tickets, ticket_site, entry)}
          )
        end

      :no_match ->
        Logger.warning(
          "[ReverseProxy.Listener] TLS handshake with unmatched SNI " <>
            "#{inspect(SiteCache.Matcher.normalize(sni))} — aborting " <>
            "(no certificate served)"
        )

        emit_reverse(:handshake_refused, %{count: 1}, %{reason: :no_sni_match, mode: :tls})
        _ = :ssl.handshake_cancel(hello_socket)
    end
  end

  # The connection's tracker is the one of the site its server name
  # matched when it was read ahead of the handshake. The site is matched
  # again from the hello `:ssl` parsed; should the two differ (the site
  # cache changed in between), the connection carries another site's key
  # and gets no tickets.
  @doc false
  @spec site_tickets(:tickets | :no_tickets, {term(), term()} | nil, map()) ::
          :tickets | :no_tickets
  def site_tickets(:tickets, {_listen_socket, site_id}, %{site_id: site_id}), do: :tickets
  def site_tickets(_tickets, _ticket_site, _entry), do: :no_tickets

  # The key exchange policy is Require (enforced) for this site's host (a
  # host exception, the site's own setting or the tenant's) and the client's
  # hello lists no post-quantum group: refused before
  # any certificate is served, like an unmatched SNI.
  defp refuse_classical_client(hello_socket, entry, sni) do
    Logger.warning(
      "[ReverseProxy.Listener] TLS client for #{inspect(SiteCache.Matcher.normalize(sni))} " <>
        "offered no post-quantum key exchange and the policy requires one — aborting"
    )

    emit_reverse(:handshake_refused, %{count: 1}, %{
      reason: :key_exchange_required,
      site_id: entry.site_id,
      tenant_id: entry.tenant_id
    })

    _ = :ssl.handshake_cancel(hello_socket)
  end

  defp continue_handshake(
         hello_socket,
         entry,
         sni,
         key_exchange,
         conn,
         {policy_opts, tickets}
       ) do
    with {:ok, cert_opts} <- site_cert_options(entry),
         {:ok, client_opts} <- client_certificate_options(entry) do
      # Only a site that asks for no client certificate resumes: a resumed
      # handshake exchanges none, so a ticket from such a site must not
      # open one that verifies or reads the client's certificate.
      ticket_opts =
        SessionTickets.continue_options(tickets, client_opts == []) ++
          session_reuse_options(client_opts == [], policy_opts)

      do_continue_handshake(
        hello_socket,
        entry,
        {sni, key_exchange},
        conn,
        cert_opts ++ client_opts ++ policy_opts ++ ticket_opts
      )
    else
      {:error, reason} ->
        # Already logged with context by site_cert_options/1 or
        # client_certificate_options/1.
        emit_reverse(:handshake_refused, %{count: 1}, %{
          reason: if(reason == :client_ca_unavailable, do: reason, else: :cert_unavailable),
          site_id: entry.site_id,
          tenant_id: entry.tenant_id
        })

        _ = :ssl.handshake_cancel(hello_socket)
    end
  end

  # TLS 1.2 session reuse, which the hello switched off: back on for a
  # site that asks for no client certificate. A reused session exchanges
  # no certificate either, so on a site that asks for one it would let a
  # client back in after its CA left the bundle. OTP refuses the option
  # when no version below TLS 1.3 is allowed; a policy that names no
  # versions leaves OTP's own, which include TLS 1.2.
  @doc false
  @spec session_reuse_options(boolean(), keyword()) :: keyword()
  def session_reuse_options(true = _open_site?, policy_opts) do
    if :"tlsv1.2" in Keyword.get(policy_opts, :versions, [:"tlsv1.2"]),
      do: [reuse_sessions: true],
      else: []
  end

  def session_reuse_options(false, _policy_opts), do: []

  # Does the site's handshake ask the client for a certificate? The same
  # answer as `client_certificate_options/1` being non-empty or refusing,
  # without its log lines; a test holds the two together.
  @doc false
  @spec asks_client_certificate?(map()) :: boolean()
  def asks_client_certificate?(entry) do
    case Map.get(entry, :client_certificate) do
      :required ->
        true

      :optional ->
        match?([_ | _], Map.get(entry, :client_cas)) or signs_in_with_certificate?(entry)

      _none ->
        signs_in_with_certificate?(entry)
    end
  end

  defp do_continue_handshake(
         hello_socket,
         entry,
         {sni, {offered_pq, key_exchange_mode}},
         conn,
         site_opts
       ) do
    continue_opts =
      site_opts ++
        [
          alpn_preferred_protocols: ["h2", "http/1.1"],
          # OTP defaults minus static ECDH — see TLSConfig.server_cipher_suites/0.
          ciphers: TLSConfig.server_cipher_suites(),
          # OTP's TLS 1.3 defaults minus the SHA-1 legacy schemes, so a
          # TLS 1.2 client offering nothing better is refused rather than
          # answered with an `RSA+SHA1` ServerKeyExchange (F34). Pinning
          # the TLS *1.2* default list here instead is the trap: it has no
          # TLS 1.3 scheme, so ECDSA/Ed25519 site certificates then fail.
          signature_algs: TLSConfig.server_signature_algs()
          # NOTE: no `signature_algs_cert` here. OTP consults that list
          # when it picks the HANDSHAKE signature too, so setting it to
          # the full list puts `RSA+SHA224` and `RSA+SHA1` back on the
          # table (measured live 2026-08-27, F34). A client certificate
          # is therefore checked against these schemes too, and a SHA-1
          # signed one is refused — and a SHA-1-signed SITE certificate
          # is still served either way (also measured).
        ]

    case :ssl.handshake_continue(hello_socket, continue_opts, @handshake_timeout_ms) do
      {:ok, ssl_socket} ->
        # TLS handshake complete — release the transient handshake token
        # before dispatching into the long-lived codec (the connection is
        # capped from here by ConnectionTracker/max_total_connections).
        # Synchronous, so the token can no longer be reclaimed (and the
        # socket closed) once the connection starts serving.
        ConnectionAdmission.complete_handshake(conn.token)

        alpn =
          case :ssl.negotiated_protocol(ssl_socket) do
            {:ok, protocol} -> protocol
            {:error, _} -> nil
          end

        tls_meta = %{
          client_ip: conn.client_ip,
          sni_hostname: SiteCache.Matcher.normalize(sni),
          alpn_protocol: alpn,
          client_cert: client_identity(ssl_socket, entry),
          client_certificate_der: peer_certificate(ssl_socket),
          # Version, cipher, key exchange and resumption, recorded on the
          # inbound connection row like the other doors' TLS legs.
          tls_info: TlsInfoExtractor.extract_tls_info(ssl_socket),
          client_offered_post_quantum: offered_pq,
          # The mode the handshake ran under (exception, site or tenant),
          # so the recorder marks "would refuse" by the same rule.
          key_exchange_mode: key_exchange_mode
        }

        emit_reverse(
          :handshake,
          %{duration: System.monotonic_time(:microsecond) - conn.started_us},
          %{
            sni: tls_meta.sni_hostname,
            site_id: entry.site_id,
            tenant_id: entry.tenant_id,
            alpn: alpn
          }
        )

        case alpn do
          "h2" -> Ingress.handle_h2(ssl_socket, entry, tls_meta)
          _ -> Ingress.handle_h1_tls(ssl_socket, entry, tls_meta)
        end

      {:error, reason} ->
        Logger.warning(
          "[ReverseProxy.Listener] TLS handshake failed for SNI site " <>
            "#{entry.hostname}: #{inspect(reason)}"
        )

        emit_reverse(:handshake_refused, %{count: 1}, %{
          reason: :handshake_failed,
          site_id: entry.site_id,
          tenant_id: entry.tenant_id
        })

        safe_close(hello_socket)
    end
  end

  # A site that asks for a client certificate verifies the chain against its
  # client CA bundle; `fail_if_no_peer_cert` makes `:required` refuse a
  # client that sends none in the handshake, with `certificate_required`.
  # The default `verify_fun` stands, so an expired, unknown or wrongly
  # signed certificate fails the handshake in both modes. A site with no
  # usable bundle (the validation keeps one out, a row written another way
  # does not) fails closed when it requires a certificate: serving it
  # without one would let anyone in.
  @doc false
  @spec client_certificate_options(map()) :: {:ok, keyword()} | {:error, :client_ca_unavailable}
  def client_certificate_options(%{client_certificate: mode, client_cas: [_ | _] = cas})
      when mode in [:optional, :required] do
    {:ok, [verify: :verify_peer, cacerts: cas, fail_if_no_peer_cert: mode == :required]}
  end

  def client_certificate_options(%{client_certificate: :required} = entry) do
    Logger.error(
      "[ReverseProxy.Listener] site #{entry.hostname} requires a client certificate " <>
        "but has no usable client CA bundle — aborting TLS handshake"
    )

    {:error, :client_ca_unavailable}
  end

  def client_certificate_options(entry) do
    cond do
      signs_in_with_certificate?(entry) ->
        {:ok, sign_in_certificate_options()}

      Map.get(entry, :client_certificate) == :optional ->
        Logger.warning(
          "[ReverseProxy.Listener] site #{entry.hostname} asks for an optional client " <>
            "certificate but has no usable client CA bundle — not asking for one"
        )

        {:ok, []}

      true ->
        {:ok, []}
    end
  end

  defp signs_in_with_certificate?(entry) do
    Map.get(entry, :sign_in, :open) != :open and
      :client_certificate in Map.get(entry, :sign_in_methods, [])
  end

  # A site that signs clients in with a client certificate, and verifies none
  # against a CA bundle of its own, asks for one with the forward door's
  # options (`SecureIngress`): `verify_peer` with an accept-all `verify_fun`
  # puts the CertificateRequest on the wire without validating a chain,
  # `cacerts: []` and `certificate_authorities: false` name no authority in
  # TLS 1.2 or 1.3 (a client that honours the hint would otherwise send
  # none), and `fail_if_no_peer_cert: false` lets a client without one
  # connect. The certificate is matched by fingerprint per request
  # (`Proxy.ReverseSignIn`). A site with a bundle verifies the chain first
  # (above) and its requests are then signed in the same way.
  defp sign_in_certificate_options do
    [
      signature_algs_cert: TLSConfig.server_signature_algs_cert(),
      verify: :verify_peer,
      fail_if_no_peer_cert: false,
      cacerts: [],
      certificate_authorities: false,
      verify_fun: {fn _cert, _event, state -> {:valid, state} end, []}
    ]
  end

  defp client_identity(ssl_socket, %{client_certificate: mode})
       when mode in [:optional, :required] do
    case :ssl.peercert(ssl_socket) do
      {:ok, der} -> ClientIdentity.from_der(der)
      {:error, _no_certificate} -> nil
    end
  end

  defp client_identity(_ssl_socket, _entry), do: nil

  # The DER of the certificate the client presented, for sign-in
  # (`Proxy.ReverseSignIn`); nil when it sent none or the site asked for none.
  defp peer_certificate(ssl_socket) do
    case :ssl.peercert(ssl_socket) do
      {:ok, der} -> der
      {:error, _no_peercert} -> nil
    end
  end

  defp site_cert_options(%{cert_id: cert_id, tenant_id: tenant_id, hostname: hostname})
       when is_binary(cert_id) do
    case SiteCache.cert_options(cert_id, tenant_id) do
      {:ok, options} ->
        {:ok, options}

      {:error, reason} ->
        Logger.error(
          "[ReverseProxy.Listener] failed to load certificate #{cert_id} " <>
            "for site hostname #{hostname}: #{inspect(reason)} — aborting handshake"
        )

        {:error, reason}
    end
  end

  defp site_cert_options(%{hostname: hostname}) do
    Logger.warning(
      "[ReverseProxy.Listener] site hostname #{hostname} has no server " <>
        "certificate — aborting TLS handshake"
    )

    {:error, :no_certificate}
  end

  # The `:sni` ClientHello extension arrives as a charlist hostname on
  # current OTP (`~c"host"`); handle the tagged/binary shapes defensively
  # and `:undefined`/absent as nil (→ `SiteCache.match(nil)` = :no_match).
  defp extension_sni(extensions) when is_map(extensions) do
    case Map.get(extensions, :sni) do
      {:sni, host} -> host
      host when is_list(host) or is_binary(host) -> host
      _ -> nil
    end
  end

  defp extension_sni(_), do: nil

  # ── metrics telemetry (feature 033, contract C2) ──────────────────────
  #
  # The reverse listeners were uninstrumented, so an installation serving
  # inbound traffic showed nothing under "are the front doors healthy?".
  # These land in the installation-global snapshot: at accept/handshake-refusal
  # time there is often no site — and therefore no tenant — to attribute to.
  defp emit_reverse(event, measurements, metadata) do
    :telemetry.execute([:alternera, :reverse_proxy, event], measurements, metadata)
    :ok
  rescue
    _ -> :ok
  end

  defp safe_close(socket) when is_port(socket), do: :gen_tcp.close(socket)
  defp safe_close(socket), do: :ssl.close(socket)
end
