defmodule Alternera.Proxy.SecureIngress.SessionTickets do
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

  ## The reverse door

  `ReverseProxy.Listener` upgrades an accepted socket too, and pauses the
  handshake at the ClientHello to pick the site by SNI, so it has the same
  OTP gap. It gets the same replica with these differences:

    * **One tracker per site.** A tracker's key is what encrypts its
      tickets, so a key per site keeps a ticket on the site that issued it.
      OTP's ticket carries the server name since 29.2, but OTP compares it
      only where an `sni_fun` chose the certificate, and never when the
      client sends no name; the key holds for every connection. A
      ticket offered to another site, of the same tenant or another, does
      not decrypt there and the client gets a full handshake.
    * The tracker goes onto the connection before `:ssl` reads the hello,
      so the listener has to know the site first: `peek_server_name/2`
      reads the ClientHello off the socket, takes the server name from it
      and puts the bytes back (`:gen_tcp.unrecv/2`) for `:ssl` to read
      again. `prepare_hello/3` does what needs no site before that, while
      the client is still making its hello, and `handshake_hello/5` then
      takes the site's tracker, started on
      the site's first connection and kept in an ETS table the listener
      owns (`init_reverse_tracker/1`).
    * The trackers and the fallback latch are apart from the ingress's, and
      the tickets are `:stateless`: no client certificate inside.
    * A site that asks for a client certificate (a CA bundle of its own, or
      certificate sign-in) does not resume at all: it passes
      `session_tickets: :disabled` at `:ssl.handshake_continue/3`, which
      makes OTP ignore an offered ticket and issue none
      (`continue_options/2`). A resumed handshake exchanges no certificate.
      The listener gives such a site no tracker either, and no TLS 1.2
      session reuse (`Listener.session_reuse_options/2`).

  What a resumed handshake saves is the certificate exchange, the signature
  and its check: more for an RSA site certificate than for an EC one (the
  key exchange runs either way). Switched off with `session_resumption:
  false` under `:reverse_proxy`
  (`ALTERNERA_REVERSE_PROXY_SESSION_RESUMPTION`).
  """

  require Logger

  alias Alternera.Licensing
  alias Alternera.Proxy.SecureIngress
  alias Alternera.Proxy.TlsHandshakeParser

  # listen_socket => tracker pid. A map, not a single slot: a node can run
  # several HttpProxyServer instances at once (the shutdown test starts
  # extras), and a single key would let the second listener's tracker
  # clobber — and its shutdown orphan — the first listener's resumption.
  @trackers_key {__MODULE__, :trackers}
  # Latched to true on the first handshake-path fallback; cleared by the
  # next init_tracker. See fall_back/2.
  @fallback_latch_key {__MODULE__, :fallback_latched}

  # The reverse TLS listener's trackers and latch, apart from the ingress's:
  # the two doors issue different kinds of ticket (see "The reverse door"
  # in the moduledoc), and a ticket of one must not decrypt at the other.
  # The term is a map of listen socket to the ETS table of that listener's
  # trackers, one row `{site, tracker pid}` per site: a table because sites
  # are added while the node runs, and every `:persistent_term.put/2` of a
  # changed term scans all processes.
  @reverse_trackers_key {__MODULE__, :trackers, :reverse}

  # The most a ClientHello may be for its server name to be read ahead of
  # the handshake; a longer one is left to `:ssl` and gets no tickets.
  # A ClientHello with post-quantum key shares is under 2,000 bytes; one
  # TLS record holds 16,384.
  @max_peek_bytes 16_384
  @reverse_fallback_latch_key {__MODULE__, :fallback_latched, :reverse}

  defp trackers_key(:secure_ingress), do: @trackers_key
  defp trackers_key(:reverse), do: @reverse_trackers_key

  defp latch_key(:secure_ingress), do: @fallback_latch_key
  defp latch_key(:reverse), do: @reverse_fallback_latch_key

  defp label(:secure_ingress), do: "[SecureIngress]"
  defp label(:reverse), do: "[ReverseProxy.Listener]"

  # `:stateless_with_cert` carries the client's certificate in the ticket,
  # which the ingress's fingerprint sign-in needs. The reverse door resumes
  # only for sites that ask for no client certificate, so its tickets carry
  # none.
  defp ticket_mode(:secure_ingress), do: :stateless_with_cert
  defp ticket_mode(:reverse), do: :stateless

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
    init_tracker(listen_socket, :secure_ingress, fn ->
      enabled?() and Licensing.feature_enabled_at_boot?(:secure_ingress)
    end)
  end

  @doc """
  The same for the reverse TLS listener, called from its init with its
  listen socket. It starts no tracker: it makes the table the listener's
  per-site trackers go into, owned by the calling process, so the table
  goes when the listener does. Never raises.
  """
  def init_reverse_tracker(listen_socket) do
    prune_reverse_tables()
    :persistent_term.erase(latch_key(:reverse))

    if reverse_enabled?() do
      table =
        :ets.new(:alternera_reverse_ticket_trackers, [:set, :public, read_concurrency: true])

      tables = :persistent_term.get(@reverse_trackers_key, %{})
      :persistent_term.put(@reverse_trackers_key, Map.put(tables, listen_socket, table))

      Logger.info(
        "#{label(:reverse)} TLS 1.3 session resumption enabled " <>
          "(#{ticket_description(:reverse)})"
      )
    end

    :ok
  catch
    kind, reason ->
      Logger.error(
        "#{label(:reverse)} session-ticket setup raised: " <>
          "#{inspect({kind, reason})} — TLS works, but without session resumption"
      )

      :ok
  end

  defp prune_reverse_tables do
    tables = :persistent_term.get(@reverse_trackers_key, %{})
    live = Map.filter(tables, fn {_socket, table} -> :ets.info(table, :size) != :undefined end)

    if map_size(live) != map_size(tables) do
      :persistent_term.put(@reverse_trackers_key, live)
    end

    :ok
  end

  # The tracker of one site of one listener, started on the site's first
  # connection. Nil when resumption is off, latched off or cannot start.
  defp site_tracker(listen_socket, site) do
    with false <- :persistent_term.get(latch_key(:reverse), false),
         %{^listen_socket => table} <- :persistent_term.get(@reverse_trackers_key, %{}) do
      case :ets.lookup(table, site) do
        [{^site, tracker}] ->
          if Process.alive?(tracker),
            do: tracker,
            else: replace_site_tracker(table, listen_socket, site, tracker)

        [] ->
          start_site_tracker(table, listen_socket, site)
      end
    else
      _off_or_unknown_listener -> nil
    end
  rescue
    # The table went with its listener between the two reads.
    ArgumentError -> nil
  end

  # A tracker is restarted by nobody (OTP supervises it as temporary), so
  # one that died takes its site's resumption with it until it is replaced
  # here. Its tickets are lost with its key.
  defp replace_site_tracker(table, listen_socket, site, dead) do
    Logger.warning(
      "#{label(:reverse)} the session-ticket tracker of site #{inspect(site)} is gone — " <>
        "starting a new one; tickets it issued no longer resume"
    )

    :ets.delete_object(table, {site, dead})
    start_site_tracker(table, listen_socket, site)
  end

  defp start_site_tracker(table, listen_socket, site) do
    case start_ticket_tracker(listen_socket, :reverse) do
      {:ok, tracker} ->
        if :ets.insert_new(table, {site, tracker}) do
          tracker
        else
          # Another connection of the site got there first: one key per
          # site, so its tracker stands and this one goes.
          stop_tracker(tracker)

          case :ets.lookup(table, site) do
            [{^site, winner}] -> winner
            [] -> nil
          end
        end

      {:error, reason} ->
        fall_back({:tracker_start, reason}, :reverse)
        nil
    end
  rescue
    # The table went with its listener. That is no failure of the tracker,
    # and the latch belongs to the listener that has started since.
    ArgumentError -> nil
  catch
    kind, reason ->
      fall_back({:tracker_start, {kind, reason}}, :reverse)
      nil
  end

  defp stop_tracker(tracker) do
    _ = :supervisor.terminate_child(:tls_server_session_ticket_sup.sup_name(:normal), tracker)
    :ok
  catch
    # The supervisor went down with the ssl application.
    :exit, _reason -> :ok
  end

  @doc """
  Stops the trackers of a listener whose site `served?` no longer knows: a
  site that was deleted or switched off would otherwise keep its tracker
  until the listener restarts. The listener calls it on a timer.
  """
  @spec prune_site_trackers(:gen_tcp.socket(), (term() -> boolean())) :: :ok
  def prune_site_trackers(listen_socket, served?) do
    with %{^listen_socket => table} <- :persistent_term.get(@reverse_trackers_key, %{}) do
      for {site, tracker} <- :ets.tab2list(table), not served?.(site) do
        :ets.delete_object(table, {site, tracker})
        stop_tracker(tracker)
      end
    end

    :ok
  rescue
    # The table went with its listener.
    ArgumentError -> :ok
  end

  @doc false
  # The live trackers of a listener, by site (for tests).
  @spec reverse_trackers(:gen_tcp.socket()) :: %{optional(term()) => pid()}
  def reverse_trackers(listen_socket) do
    case :persistent_term.get(@reverse_trackers_key, %{}) do
      %{^listen_socket => table} -> Map.new(:ets.tab2list(table))
      _none -> %{}
    end
  rescue
    ArgumentError -> %{}
  end

  defp init_tracker(listen_socket, scope, enabled_fun) do
    prune_dead_trackers(scope)
    :persistent_term.erase(latch_key(scope))

    if enabled_fun.() do
      start_tracker(listen_socket, scope)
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
        "#{label(scope)} session-ticket tracker init raised: " <>
          "#{inspect({kind, reason})} — TLS works, but without session resumption"
      )

      :ok
  end

  defp start_tracker(listen_socket, scope) do
    # Args mirror tls_socket:listen/3's tracker start: mode, lifetime and
    # store size from ssl's own config, max_early_data 0 (never enabled
    # here), anti-replay off (see moduledoc), random per-boot seed.
    case start_ticket_tracker(listen_socket, scope) do
      {:ok, tracker} ->
        register_tracker(listen_socket, tracker, scope)

        Logger.info(
          "#{label(scope)} TLS 1.3 session resumption enabled " <>
            "(#{ticket_description(scope)})"
        )

        :ok

      {:error, reason} ->
        Logger.error(
          "#{label(scope)} could not start the session-ticket tracker: " <>
            "#{inspect(reason)} — TLS works, but without session resumption"
        )

        :ok
    end
  end

  # Args mirror tls_socket:listen/3's tracker start: mode, lifetime and
  # store size from ssl's own config, max_early_data 0 (0-RTT is never
  # enabled here), anti-replay off (see moduledoc), a random seed per
  # tracker. The tracker monitors the listen socket and dies with it.
  defp start_ticket_tracker(listen_socket, scope) do
    :tls_server_session_ticket_sup.start_child([
      listen_socket,
      ticket_mode(scope),
      :ssl_config.get_ticket_lifetime(),
      :ssl_config.get_ticket_store_size(),
      0,
      :undefined,
      :undefined
    ])
  end

  defp ticket_description(:secure_ingress), do: "stateless tickets with client-cert retention"

  defp ticket_description(:reverse),
    do: "stateless tickets with a key per site, for sites that ask for no client certificate"

  defp register_tracker(listen_socket, tracker, scope) do
    trackers = :persistent_term.get(trackers_key(scope), %{})
    :persistent_term.put(trackers_key(scope), Map.put(trackers, listen_socket, tracker))
  end

  defp prune_dead_trackers(scope) do
    trackers = :persistent_term.get(trackers_key(scope), %{})
    live = Map.filter(trackers, fn {_socket, pid} -> Process.alive?(pid) end)

    if map_size(live) != map_size(trackers) do
      :persistent_term.put(trackers_key(scope), live)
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
  defp tracker(scope) do
    if :persistent_term.get(latch_key(scope), false) do
      nil
    else
      scope
      |> trackers_key()
      |> :persistent_term.get(%{})
      |> Enum.find_value(fn {_socket, pid} -> Process.alive?(pid) and pid end)
    end
  end

  @doc false
  # Has a failure switched resumption off until the next listener start?
  @spec fallback_latched?(:secure_ingress | :reverse) :: boolean()
  def fallback_latched?(scope \\ :secure_ingress),
    do: :persistent_term.get(latch_key(scope), false)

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
    case tracker(:secure_ingress) do
      nil ->
        plain_handshake(tcp_socket, ssl_opts, timeout)

      tracker_pid ->
        handshake_with_tickets(tcp_socket, ssl_opts, timeout, tracker_pid)
    end
  end

  @doc """
  The server name of the ClientHello waiting on an accepted socket, read
  ahead of the handshake so the listener can pick the site's ticket tracker.

  Returns `{:ok, name}` with the bytes put back on the socket for `:ssl` to
  read, `name` nil when no name could be read (no SNI, a hello over
  #{@max_peek_bytes} bytes, something that is not a TLS handshake): such a
  connection goes on without tickets and `:ssl` gives the verdict on it.
  `{:error, reason}` when the socket failed or nothing complete arrived in
  `timeout`.
  """
  @spec peek_server_name(:gen_tcp.socket(), timeout()) :: {:ok, binary() | nil} | {:error, term()}
  def peek_server_name(tcp_socket, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    peek_hello(tcp_socket, {<<>>, <<>>, <<>>}, deadline)
  end

  defp peek_hello(tcp_socket, state, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case :gen_tcp.recv(tcp_socket, 0, remaining) do
      {:ok, data} ->
        case hello_step(state, data) do
          {:more, state} -> peek_hello(tcp_socket, state, deadline)
          {:complete, read} -> put_back(tcp_socket, read, hello_server_name(read))
          {:unreadable, read} -> put_back(tcp_socket, read, nil)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp put_back(tcp_socket, read, name) do
    with :ok <- :gen_tcp.unrecv(tcp_socket, read), do: {:ok, name}
  end

  defp hello_server_name(read) do
    case TlsHandshakeParser.parse_client_hello(read) do
      {:ok, %{sni_hostname: name}} when is_binary(name) and name != "" -> name
      _no_name -> nil
    end
  end

  # One read further into the ClientHello. The state is `{read, tail,
  # hello}`: every byte read (to put back), the bytes after the last whole
  # record, and the handshake records' fragments joined. Each byte is
  # looked at once, so a client that sends its hello a byte at a time costs
  # no more than one that sends it whole.
  defp hello_step({read, tail, hello}, data) do
    read = read <> data

    if byte_size(read) > @max_peek_bytes do
      {:unreadable, read}
    else
      case take_records(tail <> data, hello) do
        {:open, tail, hello} ->
          case hello_verdict(hello) do
            :more -> {:more, {read, tail, hello}}
            verdict -> {verdict, read}
          end

        {:closed, hello} ->
          {if(hello_verdict(hello) == :complete, do: :complete, else: :unreadable), read}

        :unreadable ->
          {:unreadable, read}
      end
    end
  end

  # The whole handshake records at the head of `bytes`, their fragments
  # appended to `hello`. `:open` with what is left while the bytes end
  # inside a record or between two, `:closed` once something that is not a
  # handshake record follows.
  #
  # The first handshake message must be a client_hello (type 1), which its
  # first byte says before the record is whole.
  defp take_records(<<22, 3, _minor, _length::16, type, _rest::binary>>, <<>>) when type != 1,
    do: :unreadable

  # An empty handshake fragment is not allowed (RFC 8446 section 5.1), and
  # a stream of them would be read without ever getting anywhere.
  defp take_records(<<22, 3, _minor, 0::16, _rest::binary>>, _hello), do: :unreadable

  defp take_records(<<22, 3, _minor, length::16, rest::binary>> = bytes, hello) do
    case rest do
      <<fragment::binary-size(^length), more::binary>> -> take_records(more, hello <> fragment)
      _partial -> {:open, bytes, hello}
    end
  end

  defp take_records(<<>> = bytes, hello), do: {:open, bytes, hello}
  defp take_records(<<22>> = bytes, hello), do: {:open, bytes, hello}
  defp take_records(<<22, 3>> = bytes, hello), do: {:open, bytes, hello}
  defp take_records(<<22, 3, _minor>> = bytes, hello), do: {:open, bytes, hello}
  defp take_records(<<22, 3, _minor, _length_byte>> = bytes, hello), do: {:open, bytes, hello}
  defp take_records(_other, hello), do: {:closed, hello}

  defp hello_verdict(<<1, length::24, body::binary>>) when byte_size(body) >= length,
    do: :complete

  defp hello_verdict(<<1, length::24, _body::binary>>) when length > @max_peek_bytes,
    do: :unreadable

  defp hello_verdict(<<1, _rest::binary>>), do: :more
  defp hello_verdict(<<>>), do: :more
  defp hello_verdict(_not_a_client_hello), do: :unreadable

  @doc false
  # Whether `read` holds a whole ClientHello: its handshake records'
  # fragments, joined, start with a client_hello header and reach its
  # length. `:unreadable` for anything else and for one over the limit.
  @spec hello_progress(binary()) :: :more | :complete | :unreadable
  def hello_progress(read) do
    case hello_step({<<>>, <<>>, <<>>}, read) do
      {:more, _state} -> :more
      {verdict, _read} -> verdict
    end
  end

  @doc """
  The first step of the reverse listener's handshake, taken before the
  server name is read: the work that does not depend on the site (option
  processing, the socket's options, the session-id tracker), done while
  the client is still making its hello.

  Returns `{:prepared, connection}` for `handshake_hello/5`, or `:plain`
  when the listener has no tickets (switched off, latched off, or the
  preparation fell back): there is then no reason to read the server name.
  """
  @spec prepare_hello(:gen_tcp.socket(), keyword(), :gen_tcp.socket()) ::
          {:prepared, map()} | :plain
  def prepare_hello(tcp_socket, hello_opts, listen_socket) do
    with true <- reverse_available?(listen_socket),
         {:ok, connection} <- prepare_connection(tcp_socket, hello_opts, nil, :reverse) do
      {:prepared, connection}
    else
      _off_or_fallback -> :plain
    end
  end

  @doc """
  The reverse listener's paused handshake: `:ssl.handshake/3` with
  `handshake: :hello` in `hello_opts`, on a connection that carries the
  ticket tracker of `site` when there is one.

  `prepared` is what `prepare_hello/3` gave. `site` is `{listen_socket,
  site_key}`, the site the listener resolved from `peek_server_name/2`, or
  nil for a connection whose site is not known. Returns `{:ok,
  hello_socket, extensions, tickets}` or `{:error, reason}`. `tickets` is
  `:tickets` when the connection can issue and accept that site's tickets
  and `:no_tickets` when it took the plain handshake. A connection that
  came back with `:tickets` resumes unless `:ssl.handshake_continue/3` is
  given `session_tickets: :disabled`, which both refuses an offered ticket
  and issues none (`continue_options/2`).

  `hello_opts` must NOT contain `:session_tickets`.
  """
  @spec handshake_hello(
          :gen_tcp.socket(),
          keyword(),
          timeout(),
          {:prepared, map()} | :plain,
          {:gen_tcp.socket(), term()} | nil
        ) :: {:ok, :ssl.sslsocket(), map(), :tickets | :no_tickets} | {:error, term()}
  def handshake_hello(tcp_socket, hello_opts, timeout, prepared, site) do
    with {:prepared, connection} <- prepared,
         {listen_socket, site_key} <- site,
         tracker when is_pid(tracker) <- site_tracker(listen_socket, site_key) do
      trackers =
        List.keystore(
          connection.trackers,
          :session_tickets_tracker,
          0,
          {:session_tickets_tracker, tracker}
        )

      with {:ok, ssl_socket} <- start_connection_fsm(%{connection | trackers: trackers}, :reverse),
           {:ok, hello_socket, extensions} <- :ssl_gen_statem.handshake(ssl_socket, timeout) do
        {:ok, hello_socket, extensions, :tickets}
      end
    else
      # No tickets for this connection. A prepared one only had the socket
      # options set that the plain handshake sets too.
      _plain -> plain_hello(tcp_socket, hello_opts, timeout)
    end
  end

  @doc """
  Can a connection of this listener get tickets at all? False with
  resumption switched off or latched off, when reading the server name
  ahead of the handshake would buy nothing.
  """
  @spec reverse_available?(:gen_tcp.socket()) :: boolean()
  def reverse_available?(listen_socket) do
    not :persistent_term.get(latch_key(:reverse), false) and
      is_map_key(:persistent_term.get(@reverse_trackers_key, %{}), listen_socket)
  end

  defp plain_hello(tcp_socket, hello_opts, timeout) do
    with {:ok, hello_socket, extensions} <-
           :ssl.handshake(tcp_socket, [{:session_tickets, :disabled} | hello_opts], timeout) do
      {:ok, hello_socket, extensions, :no_tickets}
    end
  end

  @doc """
  The `session_tickets` option `:ssl.handshake_continue/3` takes after
  `handshake_hello/5`, as a keyword list to append: nothing for a
  connection with tickets whose site may resume, `session_tickets:
  :disabled` otherwise.

  `resumable?` is the site's answer. A site that asks for a client
  certificate must say false: a resumed handshake exchanges no certificate,
  so a ticket issued by a site that asks for none would let a client into
  one that requires one.
  """
  @spec continue_options(:tickets | :no_tickets, boolean()) :: keyword()
  def continue_options(:tickets, true), do: []
  def continue_options(_tickets, _resumable?), do: [session_tickets: :disabled]

  @doc "Reverse-door resumption enabled? (`:reverse_proxy` config, default true)."
  def reverse_enabled? do
    :alternera
    |> Application.get_env(:reverse_proxy, [])
    |> Keyword.get(:session_resumption, true)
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
    case prepare_connection(tcp_socket, ssl_opts, tracker_pid, :secure_ingress) do
      {:ok, start_args} ->
        case start_connection_fsm(start_args, :secure_ingress) do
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
  defp prepare_connection(tcp_socket, ssl_opts, tracker_pid, scope) do
    opts = [{:session_tickets, ticket_mode(scope)} | ssl_opts]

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
        setup_failed(tcp_socket, {:setup, error}, scope)

      unexpected ->
        setup_failed(tcp_socket, {:unexpected_shape, unexpected}, scope)
    end
  catch
    # ssl option validation THROWS {:error, reason} (ssl.erl handshake/3
    # catches exactly this shape) — a real problem with the options built
    # by do_handshake, not OTP drift; fallback_message/1 keeps the two
    # apart. A dead ssl supervisor exits; the generic clause covers it.
    :throw, {:error, reason} ->
      setup_failed(tcp_socket, {:ssl_options, reason}, scope)

    kind, reason ->
      setup_failed(tcp_socket, {kind, reason}, scope)
  end

  # Past the point of no return: tls_gen_connection:start_fsm/6 spawns the
  # connection tree — which takes over the socket — on its FIRST line and
  # hands control back only at the end. Falling back after entering it
  # would start a second ssl connection on the same fd while the first sat
  # orphaned in a no-timeout receive, so a crash here is a hard connection
  # error instead.
  defp start_connection_fsm(args, scope) do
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
        "#{label(scope)} resumption connection start crashed after the socket " <>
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
  defp setup_failed(tcp_socket, detail, scope) do
    case socket_error(tcp_socket) do
      nil ->
        fall_back(detail, scope)

      reason ->
        # Debug, not warning: clients filling the handshake pool produce it
        # at will, and the plain handshake's failure is logged by the caller.
        Logger.debug(
          "#{label(scope)} socket unusable before the resumption handshake " <>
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

  defp fall_back(detail, scope) do
    unless :persistent_term.get(latch_key(scope), false) do
      :persistent_term.put(latch_key(scope), true)
      Logger.warning(label(scope) <> " " <> fallback_message(detail))
    end

    :fallback
  end

  defp fallback_message({:tracker_start, reason}) do
    "could not start a site's session-ticket tracker (#{inspect(reason)}) — " <>
      "falling back to full handshakes until the next listener restart"
  end

  defp fallback_message({:ssl_options, reason}) do
    "ssl rejected the options for the resumption handshake " <>
      "(#{inspect(reason)}) — falling back to full handshakes until the next " <>
      "listener restart"
  end

  defp fallback_message(detail) do
    "session-resumption handshake path failed (#{inspect(detail)}) — " <>
      "falling back to full handshakes until the next listener restart. " <>
      "Likely an OTP upgrade changed ssl internals; resumption needs re-verification."
  end
end
