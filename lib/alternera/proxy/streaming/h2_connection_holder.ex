defmodule Alternera.Proxy.Streaming.H2ConnectionHolder do
  @moduledoc """
  Long-lived GenServer wrapping one upstream HTTP/2 connection. Multiple
  inbound H2 codecs share a holder by allocating streams on it via
  `open_stream/3`. Closes the FR-017b gap from feature 023.

  Contract: `specs/023-streaming-proxy/contracts/h2-connection-holder.md`.

  This first pass takes a **pre-connected, post-preface, post-SETTINGS-
  exchange** upstream socket (passed via `start_link/1` opts). The
  TCP/TLS connect + H2 handshake live in a follow-up wrapper (T045g);
  hoisting them here is cleanly possible but expands the surface of
  this module past what the first integration test needs.

  Owns:

    * the upstream socket (active mode)
    * upstream-side `H2HpackCodecPair`
    * upstream-side `H2FlowControl`
    * upstream-side `H2FrameRouter`
    * upstream stream-id allocator (odd ids, 1, 3, 5, ...)
    * a per-stream caller registry (`upstream_stream_id => caller`)
    * GOAWAY drain state and idle-close timer
  """

  use GenServer
  # The default wait of `open_stream/4` and `send_data/4` (`call_timeout_ms/0`).
  @call_timeout_ms 30_000

  require Logger

  alias Alternera.LogSafe
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.PoolManager
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.StreamBudget

  alias Alternera.Proxy.Streaming.{
    H2AcquireCoordinator,
    H2AlpnCache,
    H2Connector,
    H2ControlFrameAllowance,
    H2FlowControl,
    H2FrameRouter,
    H2HolderSupervisor,
    H2HpackCodecPair,
    SiteDial
  }

  alias Alternera.Proxy.TlsInfoExtractor
  alias Alternera.SSL.KeyExchange

  @rfc_default_window 65_535
  @default_max_frame_size 16_384
  @default_max_concurrent_streams 100
  @default_idle_close_ms 30_000
  # Share of a holder's advertised MAX_CONCURRENT_STREAMS at which the
  # selection stops reusing it and spawns another connection for the key —
  # the tenant's `http2_busy_threshold` when set (see `select_from_capacities/2`).
  @default_busy_threshold 0.8
  # Default per-stream receive-window target (== the connector's
  # SETTINGS_INITIAL_WINDOW_SIZE cap, see
  # `H2Connector.initial_stream_recv_window/0`). The production acquire path
  # overrides this with the adaptive (MemoryPressure-tiered) value sampled
  # once per connection in `spawn_new_holder/5`; this constant is the default
  # for holders started directly via `start_link/1` (tests) and the basis for
  # the connection-window default below.
  @stream_window_target 4_194_304
  # W5.4: the *connection-level* receive-window target is sized as a MULTIPLE
  # of the per-stream target. When the two were equal (both 4 MiB), a single
  # stalled consumer's dispatched-but-unacked bytes could pin the ENTIRE
  # shared connection window, stalling every other stream multiplexed on the
  # holder. At 4×, up to (multiple − 1) fully-stalled streams leave the rest
  # of the holder flowing. Growing the window at activation (vs the bare RFC
  # 65_535) also keeps upstream's send path unblocked under bidirectional
  # load so it keeps crediting OUR connection send window — the lazy
  # half-window crediting deadlock (`connection_send` ≈ 0 with the final
  # END_STREAM buffered) can't form.
  #
  # RECEIVE-SIDE BACKPRESSURE INVARIANT: WINDOW_UPDATE crediting only advances
  # over bytes the consumer has ACKED via `ack_recv/2` (`handle_frame({:data,
  # …})` records receipt as dispatched-but-unacked; `handle_cast({:ack_recv,
  # …})` moves acked bytes into the credit accounting). Dispatched-but-unacked
  # DATA — including frames sitting unread in a consumer's mailbox or queued
  # in a codec's `pending_send` — is therefore bounded per stream by the
  # connector's SETTINGS_INITIAL_WINDOW_SIZE (~4 MiB) and per holder by the
  # connection window (≤ @max_conn_window_target): a fast upstream feeding a
  # slow inbound client stalls at ~4 MiB in flight instead of growing the
  # consumer's mailbox without bound (OOM). A consumer that buffers before
  # writing (spy body buffering, a pipeline's response hold) must ack what it
  # buffers, or a buffer larger than the per-stream window stalls the
  # upstream before it can fill: `H2HolderCodec.accumulate_spy_buffer/5` and
  # `H1ToH2Translator` ack on accumulation, the buffer's own cap bounding it.
  @conn_window_stream_multiple 4
  # The most request DATA one write to the upstream carries
  # (`write_pending/7`).
  @max_write_bytes H2FlowControl.max_write_bytes()

  # Frames queued, and messages handled since the first of them, before the
  # queue is written even though more messages wait (`queue_frame/2`). Most
  # messages queue nothing while a download is read, so the frames alone
  # would not bound how long the first of them waits. The message that queued
  # the first frame counts as one of the 64.
  @max_queued_frames 64
  @max_queued_messages 64
  # 16 MiB at the max stream tier — the hard ceiling on per-holder
  # dispatched-but-unacked receive bytes.
  @max_conn_window_target @stream_window_target * @conn_window_stream_multiple
  # The upstream socket is `active: true` (see `set_active/2`), so what the
  # upstream sends faster than this process handles waits in its mailbox. An
  # upstream that keeps to its windows cannot have more than the connection
  # window there, plus the few frames the control-frame allowance lets
  # through. Twice the window is therefore an upstream that sends frames
  # nothing bounds (WINDOW_UPDATE, or DATA past its window) faster than they
  # are handled: the connection ends (`check_mailbox/1`). The bytes are
  # counted only when the mailbox holds `@mailbox_check_len` messages, and
  # then at most once a second unless it has doubled since.
  @mailbox_bytes_limit 2 * @max_conn_window_target
  @mailbox_check_len 256
  @mailbox_check_interval_ms 1_000
  # HEADERS without END_STREAM one stream may bring before each further one
  # is charged to the control-frame allowance: interim (1xx) heads, as many
  # as the HTTP/1.1 client takes (`H1Connection`'s `@max_interim_responses`),
  # and the final head.
  @max_stream_heads 9
  # HEADERS a stream this holder closed may still bring uncounted (a head,
  # an interim head or two, trailers: frames that crossed our RST_STREAM),
  # and how many such streams are remembered.
  @late_headers_per_stream 4
  @max_locally_closed 512
  # Upper bound on outbound DATA bytes buffered per stream when the upstream's
  # flow-control window is exhausted. Without this, a stalled upstream that
  # stops sending WINDOW_UPDATE lets `pending` grow unbounded (the send_data
  # call always replies :ok, so the caller applies no backpressure). Mirrors
  # `H2HolderCodec.@max_pending_send_per_stream` on the inbound direction.
  @max_pending_send_per_stream 16 * 1024 * 1024
  # W5.4: per-holder AGGREGATE ceiling on window-blocked `pending` bytes
  # across all streams. The per-stream cap alone allows ~1.6 GiB on one
  # holder at 100 streams; a stalled upstream connection must bound the
  # holder, not just each stream. Overflow aborts the stream attempting to
  # queue (same `:send_queue_overflow` contract as the per-stream cap).
  @max_pending_send_total 4 * @max_pending_send_per_stream
  # Boundary-slice retention bound for partially drained `pending` backlogs:
  # remainders at or below this size are :binary.copy'd out of their parent
  # chunk (see maybe_copy_boundary/1); larger ones stay as sub-binary refs.
  @boundary_copy_max 256
  # NO_ERROR, REFUSED_STREAM, CANCEL — RFC 7540 §7
  @h2_no_error 0x0
  @h2_refused_stream 0x7
  @h2_cancel 0x8
  # RFC 9113 §7: the answer to an upstream past its control-frame allowance.
  @h2_enhance_your_calm 0xB

  # ── public types ─────────────────────────────────────────────────────────

  @type stream_handle :: %{
          holder: pid(),
          upstream_stream_id: pos_integer(),
          ref: reference(),
          monitor_ref: reference(),
          outbound_record_id: String.t() | nil,
          key_exchange: String.t() | nil
        }

  @type capacity_info :: %{
          open_streams: non_neg_integer(),
          max_streams: pos_integer() | :infinity,
          draining?: boolean()
        }

  ## ── public API ──────────────────────────────────────────────────────────

  @doc """
  Look up (or spawn) a holder for the given upstream key. Returns the
  least-loaded non-draining holder; spawns a new one when every holder
  for the key is at or past the busy threshold of its advertised
  `MAX_CONCURRENT_STREAMS` (the tenant's `http2_busy_threshold`, default
  0.8), unless the key already has the tenant's
  `http2_max_connections_per_host` holders open — then the least-loaded
  holder with any headroom is reused, and when none has, the acquire
  fails with `{:error, :h2_connections_exhausted}` (the codecs may bridge
  to HTTP/1.1 on that when the tenant's `http2_fallback_to_http1` allows).

  Connect cost (TCP/TLS handshake + H2 preface + initial SETTINGS) is
  paid by the first acquisition for each key — `acquire/5` blocks
  until the upstream connection is established. Subsequent calls for
  the same key return the existing holder without further blocking.

  Opts:

    * `:connect_timeout_ms` — defaults to 10_000
    * `:tls_opts` — overrides for TLS connect (used by tests). When
      omitted, the production `acquire/5` will source TLS options
      from tenant settings via `tenant_id`. (Tenant-settings sourcing
      is deferred to T045h's wiring.)
    * `:idle_close_ms` — passed through to the holder; defaults to the
      tenant's `http2_idle_timeout_ms`.
    * `:busy_threshold`, `:max_holders` — selection overrides; default to
      the tenant's `http2_busy_threshold` and
      `http2_max_connections_per_host`. A reverse site's own upstream passes
      the site's `upstream_http2_connections` as `:max_holders`.
    * `:reverse_site_id` — with `reverse_trusted?: true`, keys the holder on
      the site (`holder_key/5`).
  """
  @spec acquire(binary() | nil, binary(), pos_integer(), :http | :https, keyword()) ::
          {:ok, pid()} | {:error, term()}
  def acquire(tenant_id, host, port, scheme, opts \\ [])
      when scheme in [:http, :https] and is_integer(port) do
    started_us = System.monotonic_time(:microsecond)
    result = pick_or_coordinate(tenant_id, host, port, scheme, opts)

    # Holder-acquire latency for the Live Monitor Metrics tab ("HTTP/2
    # Connection Acquire", the H2 counterpart of the H1 pool-checkout tile).
    # The span covers the registry fast path AND the coordinator wait — a
    # cold-start acquire pays the whole TCP+TLS+SETTINGS dial here, so a
    # rising p95 is the earliest sign of holder churn or dial stalls.
    :telemetry.execute(
      [:alternera, :streaming, :h2_holder, :acquire],
      %{duration: System.monotonic_time(:microsecond) - started_us},
      %{
        tenant_id: tenant_id,
        host: host,
        port: port,
        scheme: scheme,
        result: if(match?({:ok, _}, result), do: :ok, else: :error)
      }
    )

    result
  end

  # Registry fast path, else the per-key coordinator (which serializes into
  # `do_acquire/5` below).
  defp pick_or_coordinate(tenant_id, host, port, scheme, opts) do
    # Resolve the per-tenant upstream connect timeout once and thread it as
    # `:connect_timeout_ms` so both the acquire coordinator's wait window and
    # the connector's TCP/TLS/H2 handshake honor it. `put_new_lazy` lets an
    # explicit caller override win and skips the settings lookup on the
    # registry fast path below.
    opts =
      opts
      |> Keyword.put_new_lazy(:connect_timeout_ms, fn ->
        Alternera.Settings.get_pool_setting(tenant_id, :upstream_connect_timeout_ms)
      end)
      # Resolved once per acquire and carried into the coordinator so the
      # post-lock re-scan in `do_acquire/5` selects by the same rules.
      |> Keyword.put_new_lazy(:busy_threshold, fn ->
        Alternera.Settings.get_pool_setting(tenant_id, :http2_busy_threshold)
      end)
      # A site's own upstream (`SiteDial.site_id/1`) is capped at the site's
      # `upstream_http2_connections`, read here per acquire so every caller
      # that names the site gets its limit; the tenant's value otherwise.
      |> Keyword.put_new_lazy(:max_holders, fn -> max_holders(tenant_id, opts) end)
      # The tenant's pool generation is the last key element: a settings save
      # bumps it (`PoolManager.recreate_pools/3`), so this acquire misses every
      # holder of the previous generation and spawns one under the new
      # settings while the old ones drain.
      |> Keyword.put_new_lazy(:generation, fn -> PoolManager.generation(tenant_id) end)

    # Fast path: registry hit without coordinator round-trip. The
    # coordinator only matters when no holder exists yet for this key
    # — once one is registered, every caller can find it directly.
    #
    # `reverse_trusted?` is part of the key so reverse-proxy holders (which
    # dial their site's fixed upstream under the guard's reverse check) are
    # never reused by a forward request, which is dialed under the client check.
    key = holder_key(tenant_id, host, port, scheme, opts)

    case pick_holder(key, selection_opts(opts)) do
      {:ok, pid} ->
        {:ok, pid}

      {:ok, pid, :saturated} ->
        # At the tenant's connection limit and every holder past the busy
        # threshold: reuse the least-loaded one, but this is the same
        # outbound pressure a saturated spawn would report.
        StreamBudget.report_outbound_pressure(tenant_id)
        {:ok, pid}

      {:exhausted, _saturated?} ->
        StreamBudget.report_outbound_pressure(tenant_id)
        {:error, :h2_connections_exhausted}

      {:spawn_new, saturated?} ->
        # No reusable holder — either none exist yet, or every one is ≥80% of
        # its stream capacity (`saturated?`). The latter is genuine outbound
        # pressure: feed the StreamBudget AIMD governor so it lowers the
        # per-tenant budget and re-advertises a smaller MAX_CONCURRENT_STREAMS
        # to H2 clients (`H2HolderCodec.apply_stream_budget_update/2`), turning
        # would-be RST_STREAM(REFUSED_STREAM) overruns into cooperative
        # client-side throttling. A cold-start spawn (no holders) is NOT
        # pressure. The report is a debounced cast — it never stalls acquire.
        if saturated?, do: StreamBudget.report_outbound_pressure(tenant_id)

        # ALPN negative cache: this upstream told us "no h2" within the last
        # TTL — skip the dial entirely instead of paying a fresh TCP+TLS
        # handshake per request just to rediscover it. Consulted only AFTER
        # the registry miss: a live holder proves the upstream speaks h2 and
        # always wins. The wrapper shape is bridge-eligible in
        # `H2HolderCodec.alpn_fallback_eligible?/1`.
        case H2AlpnCache.lookup(alpn_key(key)) do
          {:hit, reason} ->
            {:error, {:alpn_no_h2_cached, reason}}

          :miss ->
            # Route through the per-key acquire coordinator so concurrent
            # acquires for the same key share one connect+handshake instead
            # of racing to spawn duplicate holders.
            result = H2AcquireCoordinator.acquire(tenant_id, host, port, scheme, opts)

            with {:error, reason} <- result do
              if H2AlpnCache.no_h2_reason?(reason),
                do: H2AlpnCache.mark_no_h2(alpn_key(key), reason)

              result
            end
        end
    end
  end

  @doc """
  Enumerate every H2 holder currently registered. Returns one map per
  holder — used by the UI/API observability surfaces to render the
  streaming substrate's holder inventory. `capacity` is best-effort
  (a holder that's mid-restart may surface `nil`).
  """
  @spec list_holders() :: [
          %{
            tenant_id: binary() | nil,
            host: binary(),
            port: pos_integer(),
            scheme: :http | :https,
            site_id: binary() | nil,
            pid: pid(),
            capacity: map() | nil
          }
        ]
  def list_holders do
    entries =
      Registry.select(Alternera.Proxy.Streaming.H2HolderRegistry, [
        {{{:"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :_}, :"$7", :_}, [],
         [
           {{:"$1", :"$2", :"$3", :"$4", :"$5", :"$7"}}
         ]}
      ])

    # `capacity/1` is a per-holder GenServer.call (5 s timeout). Fan them out
    # with Task.async_stream so one mid-restart/stalled holder can't serialize
    # the whole pass — wall-clock is bounded by a single timeout window rather
    # than N × 5 s. A failure (exit or timeout) yields capacity: nil, so
    # observability callers don't crash and `min_upstream_max_streams/3`
    # cleanly falls back to `:not_found`.
    entries
    |> Task.async_stream(
      fn {tenant_id, host, port, scheme, dial_class, pid} ->
        cap =
          try do
            case capacity(pid) do
              {:ok, c} -> c
              _ -> nil
            end
          catch
            :exit, _ -> nil
          end

        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          scheme: scheme,
          # The reverse site whose own holder it is (`holder_key/5`), else nil.
          site_id: holder_site_id(dial_class),
          pid: pid,
          capacity: cap
        }
      end,
      timeout: 6_000,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Enum.flat_map(fn
      {:ok, entry} -> [entry]
      {:exit, _} -> []
    end)
  end

  defp holder_site_id({:site, site_id}), do: site_id
  defp holder_site_id(_dial_class), do: nil

  @doc """
  Forcibly terminate every H2 holder for `tenant_id`, whatever its
  generation. Behind the tenant page's "Force Apply Pools" and the protocol
  settings save — streams in flight on the holders fail. Returns the count
  of holders terminated.
  """
  @spec stop_tenant(binary() | nil) :: non_neg_integer()
  def stop_tenant(tenant_id) do
    pids =
      Registry.select(Alternera.Proxy.Streaming.H2HolderRegistry, [
        {{{:"$1", :_, :_, :_, :_, :_, :_}, :"$2", :_}, [{:==, :"$1", tenant_id}], [:"$2"]}
      ])

    Enum.each(pids, &terminate_holder/1)

    length(pids)
  end

  @doc "The tenant ids with a holder on this node, without repeats (no `nil`)."
  @spec pooled_tenant_ids() :: [String.t()]
  def pooled_tenant_ids do
    Alternera.Proxy.Streaming.H2HolderRegistry
    |> Registry.select([
      {{{:"$1", :_, :_, :_, :_, :_, :_}, :_, :_}, [{:is_binary, :"$1"}], [:"$1"]}
    ])
    |> Enum.uniq()
  end

  @doc """
  Pids of the tenant's holders registered under a generation older than
  `generation` — the holders a recreation drains (`PoolManager`).
  """
  @spec stale_holder_pids(binary() | nil, non_neg_integer()) :: [pid()]
  def stale_holder_pids(tenant_id, generation) do
    Registry.select(Alternera.Proxy.Streaming.H2HolderRegistry, [
      {{{:"$1", :_, :_, :_, :_, :_, :"$2"}, :"$3", :_},
       [{:andalso, {:==, :"$1", tenant_id}, {:<, :"$2", generation}}], [:"$3"]}
    ])
  end

  @doc """
  Terminate one holder. `{:error, :not_found}` when the pid is not a child
  of `H2HolderSupervisor` (already gone, or an H1 pool's pid from a mixed
  drain list).
  """
  @spec terminate_holder(pid()) :: :ok | {:error, :not_found}
  def terminate_holder(pid) do
    DynamicSupervisor.terminate_child(H2HolderSupervisor, pid)
  end

  @doc """
  Ask a holder to close as soon as it carries no stream: it stops being
  selectable (`capacity/1` reports it draining) and sends the upstream
  `GOAWAY(NO_ERROR)` the moment its last stream is released — at once when
  it is already idle. Idempotent. Used by `PoolManager` to drain the
  holders of a retired generation without cutting a response short.
  """
  @spec close_when_idle(pid()) :: :ok
  def close_when_idle(holder), do: GenServer.cast(holder, :close_when_idle)

  @doc false
  # The registry key: tenant, upstream authority, the two trust/identity
  # elements and the tenant's pool generation. `H2AcquireCoordinator` keys
  # its per-key serializer on the same tuple, so the two must not drift.
  #
  # The fifth element is the dial's `reverse_trusted?`, except for a reverse
  # site's own upstream, where it is `{:site, site_id}`
  # (`SiteDial.site_id/1`): each site has HTTP/2 connections of
  # its own, as it has an HTTP/1.1 pool of its own, and `max_holders` (the
  # site's `upstream_http2_connections`) counts that site's alone.
  @spec holder_key(binary() | nil, binary(), pos_integer(), :http | :https, keyword()) ::
          tuple()
  def holder_key(tenant_id, host, port, scheme, opts) do
    {tenant_id, host, port, scheme, dial_class(opts), Keyword.get(opts, :client_identity_fp),
     Keyword.get_lazy(opts, :generation, fn -> PoolManager.generation(tenant_id) end)}
  end

  defp dial_class(opts) do
    case SiteDial.site_id(opts) do
      site_id when is_binary(site_id) -> {:site, site_id}
      nil -> Keyword.get(opts, :reverse_trusted?, false)
    end
  end

  @doc false
  # The most holders the key may have: the site's `upstream_http2_connections`
  # for a site's own upstream when it sets one, else the tenant's
  # `http2_max_connections_per_host`.
  @spec max_holders(binary() | nil, keyword()) :: pos_integer()
  def max_holders(tenant_id, opts) do
    with site_id when is_binary(site_id) <- SiteDial.site_id(opts),
         limit when is_integer(limit) <- SiteCache.upstream_http2_connections(site_id) do
      limit
    else
      _ -> Alternera.Settings.get_pool_setting(tenant_id, :http2_max_connections_per_host)
    end
  end

  # The ALPN negative cache answers for the origin, not for the site: one
  # site's dial that learned "no h2" spares every other site on the origin
  # the same failed dial. So it is keyed with a site's dial class folded back
  # to the `true` every trusted dial had before sites had holders of their own.
  defp alpn_key({tenant_id, host, port, scheme, {:site, _site_id}, fp, generation}),
    do: {tenant_id, host, port, scheme, true, fp, generation}

  defp alpn_key(key), do: key

  @doc false
  # Internal: the actual pick-or-spawn logic, called by
  # `H2AcquireCoordinator.handle_call/3` after the per-key serializer
  # has guaranteed we're the only caller for this key. Public so the
  # coordinator module can reach it; not part of the documented API.
  @spec do_acquire(binary() | nil, binary(), pos_integer(), :http | :https, keyword()) ::
          {:ok, pid()} | {:error, term()}
  def do_acquire(tenant_id, host, port, scheme, opts) do
    key = holder_key(tenant_id, host, port, scheme, opts)

    case pick_holder(key, selection_opts(opts)) do
      {:ok, pid} ->
        {:ok, pid}

      {:ok, pid, :saturated} ->
        {:ok, pid}

      {:exhausted, _saturated?} ->
        {:error, :h2_connections_exhausted}

      {:spawn_new, _saturated?} ->
        # Post-lock re-check inside the coordinator. The outbound-pressure
        # signal already fired on the `acquire/5` fast path (the hot choke
        # point for every stream open); reporting again here would only
        # double-count the same saturation, so we just spawn.
        spawn_new_holder(tenant_id, host, port, scheme, opts)
    end
  end

  # The tenant's selection rules, resolved in `pick_or_coordinate/5` and
  # carried in `opts`; a direct `do_acquire/5` caller without them gets the
  # global defaults.
  defp selection_opts(opts) do
    [
      busy_threshold: Keyword.get(opts, :busy_threshold, @default_busy_threshold),
      max_holders: Keyword.get(opts, :max_holders, :infinity)
    ]
  end

  defp pick_holder(key, selection) do
    Registry.lookup(Alternera.Proxy.Streaming.H2HolderRegistry, key)
    |> Enum.map(fn {pid, load} -> {pid, candidate_capacity(pid, load, key)} end)
    |> select_from_capacities(selection)
  rescue
    # A raised exception here is NOT an expected condition (per-candidate
    # failures are absorbed by `candidate_capacity/3`) — it means
    # `choose_best/4` or the reduce pipeline itself hit a programming error.
    # Failing safe to `:spawn_new` is correct, but log it per the project's
    # error-logging rule: silently swallowing it would let a bug drive
    # uncontrolled holder proliferation with no trace. `saturated?: false` —
    # a crashed scan is not a capacity-pressure signal. The holder cap still
    # applies: a scan that crashes on every request must not open a
    # connection for every request.
    e ->
      if holders_at_cap?(key, selection) do
        Logger.warning(
          "[H2ConnectionHolder] pick_holder/1 crashed selecting a holder for " <>
            "#{inspect(key)}: #{Exception.message(e)} — at the holder cap, opening none"
        )

        {:exhausted, true}
      else
        Logger.warning(
          "[H2ConnectionHolder] pick_holder/1 crashed selecting a holder for " <>
            "#{inspect(key)}: #{Exception.message(e)} — spawning a fresh holder"
        )

        {:spawn_new, false}
      end
  end

  # The cap on the rescue path of `pick_holder/2`, counted on what is
  # registered rather than on what answered a capacity call: the scan that
  # would tell a draining holder apart is the thing that crashed.
  defp holders_at_cap?(key, selection) do
    case Keyword.get(selection, :max_holders, :infinity) do
      max_holders when is_integer(max_holders) ->
        registered = Registry.lookup(Alternera.Proxy.Streaming.H2HolderRegistry, key)
        length(registered) >= max(max_holders, 1)

      _ ->
        false
    end
  rescue
    ArgumentError -> false
  end

  # Pure selection over `[{pid, capacity_result}]` (capacity_result is
  # `{:ok, cap_map}` or `:skip` from `candidate_capacity/3`), under the
  # tenant's rules:
  #
  #   * `:busy_threshold` — a finite holder at or past this share of its
  #     `max_streams` is not reused while another connection may be opened;
  #   * `:max_holders` — the number of non-draining holders the key may
  #     have (`:infinity` = no cap).
  #
  # Returns the least-loaded holder under the threshold as `{:ok, pid}`;
  # `{:spawn_new, saturated?}` when there is none and the cap allows one
  # more, where `saturated?` is true when at least one FINITE holder was at
  # the threshold — genuine capacity pressure, not a cold start or a
  # draining holder; at the cap, `{:ok, pid, :saturated}` for the
  # least-loaded holder that still has a free stream slot, or
  # `{:exhausted, true}` when none has. `saturated?` drives the StreamBudget
  # outbound-pressure signal in `acquire/5`.
  #
  # W8.4: each candidate is guarded individually by `candidate_capacity/3`, so
  # one dead/misbehaving holder only loses ITS candidacy — it never aborts the
  # whole scan (which would force a surplus upstream connection, against FR-037).
  @doc false
  @spec select_from_capacities([{pid(), {:ok, map()} | :skip}], keyword()) ::
          {:ok, pid()} | {:ok, pid(), :saturated} | {:spawn_new, boolean()} | {:exhausted, true}
  def select_from_capacities(caps, selection \\ []) when is_list(caps) do
    threshold = Keyword.get(selection, :busy_threshold, @default_busy_threshold)
    max_holders = Keyword.get(selection, :max_holders, :infinity)

    live =
      for {pid, {:ok, %{open_streams: open, max_streams: max} = cap}} <- caps,
          not Map.get(cap, :draining?, false),
          do: {pid, open, max}

    {best, headroom, saturated?} =
      Enum.reduce(live, {nil, nil, false}, fn
        {pid, open, :infinity}, {best, headroom, sat} ->
          {choose_best(best, pid, open, :infinity), choose_best(headroom, pid, open, :infinity),
           sat}

        # An upstream that advertises MAX_CONCURRENT_STREAMS = 0 has a
        # holder that is full with nothing open. It is neither reusable nor
        # headroom, and it is pressure. The ratio below divides by `max`,
        # and the crash that division raised took the rescue in
        # `pick_holder/2`, which opened a connection per request.
        {_pid, _open, 0}, {best, headroom, _sat} ->
          {best, headroom, true}

        {pid, open, max}, {best, headroom, sat} ->
          headroom = if open < max, do: choose_best(headroom, pid, open, max), else: headroom

          if open / max >= threshold do
            {best, headroom, true}
          else
            {choose_best(best, pid, open, max), headroom, sat}
          end
      end)

    at_cap? = is_integer(max_holders) and length(live) >= max(max_holders, 1)

    cond do
      best != nil -> {:ok, elem(best, 0)}
      not at_cap? -> {:spawn_new, saturated?}
      headroom != nil -> {:ok, elem(headroom, 0), :saturated}
      true -> {:exhausted, true}
    end
  end

  # One candidate's capacity, scan-safe, read from the load the holder
  # published as its registry value (`publish_load/1`) and never asked of the
  # holder: a `:capacity` call to every holder of the key on every acquire
  # made one holder blocked in a send hold up every caller for that upstream.
  # A dead holder (the registry drops its entry a moment after the exit) is
  # expected teardown noise — skip quietly. A registrant with no published
  # load is a real anomaly (shape drift, non-holder registrant) — skip but
  # log it.
  defp candidate_capacity(pid, load, key) do
    cond do
      not Process.alive?(pid) ->
        :skip

      capacity = published_capacity(load) ->
        capacity

      true ->
        Logger.warning(
          "[H2ConnectionHolder] candidate #{inspect(pid)} for #{inspect(key)} " <>
            "published no load (#{inspect(load)}) — skipping it"
        )

        :skip
    end
  end

  # The published load: three counters the holder writes and selection
  # reads without a message to the holder.
  @load_open_streams 1
  @load_max_streams 2
  @load_draining 3
  # `max_streams: :infinity`, which a counter cannot hold.
  @load_unlimited -1

  @doc false
  # A load holding the given values. The holder creates one at init and
  # registers it as its registry value; public for tests that stand in for a
  # holder.
  @spec new_load(non_neg_integer(), non_neg_integer() | :infinity, boolean()) ::
          :atomics.atomics_ref()
  def new_load(open_streams, max_streams, draining?) do
    load = :atomics.new(3, signed: true)
    write_load(load, open_streams, max_streams, draining?)
    load
  end

  @doc false
  # What `capacity/1` would answer, read from a published load. `nil` when
  # the registry value is not a load.
  @spec published_capacity(term()) :: {:ok, capacity_info()} | nil
  def published_capacity(load) when is_reference(load) do
    max_streams =
      case :atomics.get(load, @load_max_streams) do
        @load_unlimited -> :infinity
        n -> n
      end

    {:ok,
     %{
       open_streams: :atomics.get(load, @load_open_streams),
       max_streams: max_streams,
       draining?: :atomics.get(load, @load_draining) == 1
     }}
  rescue
    # A reference that is not an atomics array.
    ArgumentError -> nil
  end

  def published_capacity(_other), do: nil

  defp write_load(load, open_streams, max_streams, draining?) do
    max_streams = if max_streams == :infinity, do: @load_unlimited, else: max_streams

    :atomics.put(load, @load_open_streams, open_streams)
    :atomics.put(load, @load_max_streams, max_streams)
    :atomics.put(load, @load_draining, if(draining?, do: 1, else: 0))
  end

  # Called wherever one of the three values `capacity/1` reports changes: a
  # stream opened or released, the peer's SETTINGS_MAX_CONCURRENT_STREAMS,
  # the holder starting to drain.
  defp publish_load(%{load: load} = state) do
    write_load(
      load,
      map_size(state.streams),
      state.peer_max_concurrent_streams,
      state.draining?
    )

    state
  end

  # Sort key per holder: finite holders use their load ratio (0.0..1.0);
  # `:infinity` holders (upstream advertises no MAX_CONCURRENT_STREAMS) use
  # `{:inf, open_streams}` so the least-loaded one wins among them — a flat
  # 0.0 made the first holder unbeatable, concentrating all traffic on it.
  # Holders for a given key share the same upstream, so finite and infinity
  # holders never actually mix; the cross-type comparisons below only need to
  # not crash (numbers sort before tuples in Elixir term order).
  defp choose_best(nil, pid, open, :infinity), do: {pid, {:inf, open}}
  defp choose_best(nil, pid, open, max), do: {pid, open / max}

  defp choose_best({_, current_key} = current, pid, open, :infinity) do
    case current_key do
      {:inf, current_open} ->
        if open < current_open, do: {pid, {:inf, open}}, else: current

      _finite_ratio ->
        current
    end
  end

  defp choose_best({_, current_key} = current, pid, open, max) do
    new_ratio = open / max
    if new_ratio < current_key, do: {pid, new_ratio}, else: current
  end

  defp spawn_new_holder(tenant_id, host, port, scheme, opts) do
    started_us = System.monotonic_time(:microsecond)

    # Thread `tenant_id` through to the connector so its TLS opts honor
    # the tenant's ssl_verification_mode + skip list (CertificateVerifier).
    # Without this the connector defaults to verify_none — which would let
    # a self-signed upstream sneak past a `verify_peer` tenant.
    connector_opts = Keyword.put_new(opts, :tenant_id, tenant_id)

    # Sample the adaptive (MemoryPressure-tiered) receive-window target ONCE
    # per connection and thread the SAME value to (a) the connector's
    # SETTINGS_INITIAL_WINDOW_SIZE, (b) the holder's local recv bookkeeping,
    # and (c) the holder's connection-window growth target. Window targets
    # are fixed for the connection's lifetime — live connections are never
    # shrunk (matches the legacy pool's expansion-time snapshot); under RAM
    # pressure only NEW connections come up with smaller windows.
    window_target = H2Connector.initial_stream_recv_window()
    connector_opts = Keyword.put_new(connector_opts, :stream_recv_window, window_target)
    # What the connector will put on the wire: a caller's own
    # `:stream_recv_window` wins over the sampled target. The holder holds the
    # upstream to this value (`H2FlowControl.check_recv/3`), so it has to be
    # the one that was sent.
    advertised_window = Keyword.fetch!(connector_opts, :stream_recv_window)

    case H2Connector.open(host, port, scheme, connector_opts) do
      {:ok, socket, peer_settings, extra_conn_send, trailing_frames, leftover_bytes,
       tcp_connect_us} ->
        handshake_us = System.monotonic_time(:microsecond) - started_us

        record_id =
          record_outbound_open(
            socket,
            scheme,
            tenant_id,
            host,
            port,
            peer_settings,
            handshake_us,
            tcp_connect_us
          )

        holder_opts =
          [
            upstream_socket: socket,
            tenant_id: tenant_id,
            host: host,
            port: port,
            scheme: scheme,
            peer_settings: peer_settings,
            # Connection-level WINDOW_UPDATE(0) credit, complete frames the
            # peer batched after its SETTINGS (replayed via handle_frame at
            # init — W8.5), and partial-frame bytes — all read by the
            # connector in the same batch as SETTINGS and otherwise lost
            # (see H2Connector.read_until_settings).
            init_conn_send_extra: extra_conn_send,
            init_pending_frames: trailing_frames,
            init_router_bytes: leftover_bytes,
            defer_activate: true,
            grow_conn_window: true,
            # The connector advertised this SETTINGS_INITIAL_WINDOW_SIZE on
            # our behalf (the `:stream_recv_window` we sampled above) —
            # thread the same value through so the flow-control recv
            # bookkeeping matches what's on the wire. The connection-level
            # growth target is a MULTIPLE of it (W5.4) so one stalled
            # stream can't pin the shared window.
            local_initial_window_size: advertised_window,
            conn_window_target: conn_window_target_for(advertised_window),
            # The tenant's `http2_idle_timeout_ms` (global default 30 s) —
            # fixed for the holder's lifetime, like the window targets above.
            idle_close_ms:
              Keyword.get_lazy(opts, :idle_close_ms, fn ->
                Alternera.Settings.get_pool_setting(tenant_id, :http2_idle_timeout_ms)
              end),
            outbound_record_id: record_id,
            # For a `key_exchange` condition on the upstream connection: on
            # every stream's handle (`SSL.KeyExchange.condition_value/1`).
            key_exchange: KeyExchange.condition_value(socket)
          ]

        # Holder will register itself in the registry as part of init/1
        # via the :registry_key opt. This way the registered pid is the
        # holder's, not the caller's.
        holder_opts =
          holder_opts
          |> Keyword.put(:registry_key, holder_key(tenant_id, host, port, scheme, opts))
          # The holder is started by `H2HolderSupervisor`, which has no
          # `$callers`; pass this process's on. `$callers` hand-off for tests: a
          # no-op outside the test build (see `Alternera.ScopedEnv`).
          |> Keyword.put(:callers, Alternera.ScopedEnv.caller_chain())

        case H2HolderSupervisor.start_holder(holder_opts) do
          {:ok, holder} ->
            case transfer_socket_and_activate(socket, scheme, holder) do
              :ok ->
                {:ok, holder}

              {:error, reason} ->
                # Hand-off failed — kill the holder AND mark the just-recorded
                # outbound row closed so the monitor doesn't show it dangling.
                _ = GenServer.stop(holder, :normal)
                _ = record_outbound_close(record_id, tenant_id, :handoff_failed, 0)
                {:error, {:socket_handoff_failed, reason}}
            end

          {:error, reason} ->
            close_raw_socket(socket, scheme)
            _ = record_outbound_close(record_id, tenant_id, :supervisor_start_failed, 0)
            {:error, {:supervisor_start_failed, reason}}
        end

      {:error, _} = err ->
        err
    end
  end

  defp record_outbound_open(
         socket,
         scheme,
         tenant_id,
         host,
         port,
         peer_settings,
         handshake_us,
         tcp_connect_us
       ) do
    {tls_version, cipher_suite, alpn, session_resumed, key_exchange, offered} =
      tls_info(socket, scheme)

    ConnectionRecorder.record_outbound_open(%{
      # Protocol-shape value the monitor / API consumers can filter on
      # (`http1` / `http2`). The streaming-substrate's holder implementation
      # is observable via telemetry; the connection row only needs the
      # wire protocol.
      pool_type: :http2,
      host: host,
      port: port,
      connection_type: scheme,
      tenant_id: tenant_id,
      handshake_duration_us: handshake_us,
      tcp_connect_duration_us: tcp_connect_us,
      tls_version: tls_version,
      cipher_suite: cipher_suite,
      alpn_protocol: alpn,
      tls_session_resumed: session_resumed,
      key_exchange: key_exchange,
      key_exchange_offered: offered,
      max_concurrent_streams: peer_setting_value(peer_settings, :max_concurrent_streams),
      # RFC 7540 §6.5.2: when a peer omits SETTINGS_INITIAL_WINDOW_SIZE
      # the default is 65,535. Record the effective value so the monitor
      # always shows a meaningful number for the outbound connection
      # row's window column.
      initial_window_size: peer_setting_value(peer_settings, :initial_window_size) || 65_535
    })
  end

  defp record_outbound_close(id, tenant_id, reason, stream_count, byte_stats \\ %{})

  defp record_outbound_close(nil, _tenant_id, _reason, _stream_count, _byte_stats), do: :ok

  defp record_outbound_close(id, tenant_id, reason, stream_count, byte_stats) do
    stats =
      Map.merge(
        %{tenant_id: tenant_id, request_count: stream_count},
        byte_stats
      )

    ConnectionRecorder.record_outbound_close(id, reason, stats)
  end

  defp peer_setting_value(settings, key) when is_list(settings), do: Keyword.get(settings, key)
  defp peer_setting_value(settings, key) when is_map(settings), do: Map.get(settings, key)
  defp peer_setting_value(_, _), do: nil

  defp tls_info(_socket, :http), do: {nil, nil, nil, nil, nil, nil}

  defp tls_info(socket, :https) do
    case :ssl.connection_information(socket, [
           :protocol,
           :selected_cipher_suite,
           :alpn_negotiated_protocol,
           :session_resumption,
           :selected_group,
           :supported_groups
         ]) do
      {:ok, info} ->
        {normalize_tls_protocol(info[:protocol]),
         normalize_tls_cipher(info[:selected_cipher_suite]),
         normalize_tls_alpn(info[:alpn_negotiated_protocol]),
         TlsInfoExtractor.normalize_session_resumption(info[:session_resumption]),
         KeyExchange.name(info[:selected_group]),
         KeyExchange.offered_names(info[:supported_groups])}

      _ ->
        {nil, nil, nil, nil, nil, nil}
    end
  end

  defp normalize_tls_protocol(nil), do: nil
  defp normalize_tls_protocol(:"tlsv1.3"), do: "TLSv1.3"
  defp normalize_tls_protocol(:"tlsv1.2"), do: "TLSv1.2"
  defp normalize_tls_protocol(other), do: to_string(other)

  defp normalize_tls_cipher(%{cipher: c}), do: to_string(c)
  defp normalize_tls_cipher(c) when is_atom(c), do: to_string(c)
  defp normalize_tls_cipher(_), do: nil

  defp normalize_tls_alpn(b) when is_binary(b), do: b
  defp normalize_tls_alpn(_), do: nil

  defp transfer_socket_and_activate(socket, :https, holder) do
    case :ssl.controlling_process(socket, holder) do
      :ok -> activate(holder)
      err -> err
    end
  end

  defp transfer_socket_and_activate(socket, :http, holder) do
    case :gen_tcp.controlling_process(socket, holder) do
      :ok -> activate(holder)
      err -> err
    end
  end

  defp close_raw_socket(socket, :https), do: :ssl.close(socket)
  defp close_raw_socket(socket, :http), do: :gen_tcp.close(socket)

  @doc """
  Start a holder for an already-established upstream H2 connection.

  Required opts:

    * `:upstream_socket` — the open `:gen_tcp.socket()` or
      `:ssl.sslsocket()` past preface + initial SETTINGS exchange.
    * `:tenant_id`, `:host`, `:port`, `:scheme` — registry key (also
      surfaced in telemetry).

  Optional opts:

    * `:peer_settings` — keyword list of peer's most recent SETTINGS
      frame contents. Defaults to RFC defaults.
    * `:idle_close_ms` — defaults to 30_000.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Open a new H2 stream on this holder. The calling process becomes the
  stream's owner — it receives all upstream events tagged with the
  returned `ref`. If the caller dies before the stream completes, the
  holder sends `RST_STREAM(CANCEL)` to upstream and releases the slot.

  Options:

    * `:ack_sends` — when `true` the owner also receives
      `{:h2_stream, ref, {:data_sent, nbytes}}` each time request DATA for
      this stream has been WRITTEN to the upstream socket (at once, or later
      when a WINDOW_UPDATE drains `pending`). An owner that credits its own
      peer only on these events keeps what it has handed to the holder but
      the holder has not written yet — queued casts in the mailbox included,
      which no cap inside the holder can see — below its own receive window.
      Defaults to `false`.
    * `:batch_events` — when `true` the owner takes the response DATA one
      socket read carried for several of its streams as ONE message,
      `{:h2_streams, [{ref, {:data, bytes, false}}, ...]}`, in place of an
      `{:h2_stream, ref, {:data, bytes, false}}` each. A read that carries
      DATA for one of its streams still arrives as that single message.
      Defaults to `false`.
    * `:timeout` — how long the call waits for the holder, 30_000 by
      default; a Request step's call passes the time left to its deadline.
  """
  @spec open_stream(pid(), [{binary(), binary()}], boolean(), keyword()) ::
          {:ok, stream_handle()} | {:error, :no_capacity | :goaway | term()}
  def open_stream(holder, decoded_headers, end_stream?, opts \\ [])
      when is_list(decoded_headers) do
    stream_opts = %{
      ack_sends?: Keyword.get(opts, :ack_sends, false),
      batch_events?: Keyword.get(opts, :batch_events, false)
    }

    GenServer.call(
      holder,
      {:open_stream, self(), decoded_headers, end_stream?, stream_opts},
      Keyword.get(opts, :timeout, @call_timeout_ms)
    )
  catch
    :exit, reason ->
      # The holder can die between selection and this call (idle close /
      # crash). An uncaught exit would take the CALLER down — for
      # H2HolderCodec that tears down the whole inbound H2 connection
      # (every multiplexed stream) over one racing stream. Surface it as an
      # error so only this stream fails; callers already handle `{:error, _}`.
      Logger.warning("[H2ConnectionHolder] open_stream call exited: #{inspect(reason)}")
      {:error, {:holder_unavailable, exit_call_reason(reason)}}
  end

  @doc """
  How long `open_stream/4` and `send_data/4` wait for the holder unless told
  otherwise (`:timeout`): 30 s. Callers that bound a wait of their own by
  these calls read it here.
  """
  @spec call_timeout_ms() :: pos_integer()
  def call_timeout_ms, do: @call_timeout_ms

  @doc """
  Send DATA on a stream. `timeout` bounds the wait for the holder, 30_000 by
  default; a Request step's call passes the time left to its deadline.

  `:ok` says the holder took the bytes, not that they are on the socket: while
  other messages wait for the holder they may still be queued behind this
  reply, at most 64 KiB, 64 frames or 64 messages (`queue_frame/2`), and
  while the upstream's flow-control window is shut they wait for it, up to
  16 MiB a stream. A caller that must know when they were written opens the
  stream with `:ack_sends` and counts the `{:data_sent, n}` events.
  """
  @spec send_data(stream_handle(), iodata(), boolean(), timeout()) :: :ok | {:error, term()}
  def send_data(
        %{holder: holder, upstream_stream_id: sid},
        bytes,
        end_stream? \\ false,
        timeout \\ @call_timeout_ms
      ) do
    GenServer.call(holder, {:send_data, sid, IO.iodata_to_binary(bytes), end_stream?}, timeout)
  catch
    :exit, reason ->
      Logger.warning("[H2ConnectionHolder] send_data call exited: #{inspect(reason)}")
      {:error, {:holder_unavailable, exit_call_reason(reason)}}
  end

  @doc """
  Async variant of `send_data/3` (cast — never blocks the caller). The holder
  never blocks in the synchronous call either (it buffers window-blocked bytes
  into `pending` and replies immediately), so per-DATA-frame callers like
  `H2HolderCodec` gain nothing from the round-trip except head-of-line
  blocking their own event loop. Errors the call used to return are pushed to
  the stream's owner via the event channel instead:

      {:h2_stream, ref, {:send_error, :send_queue_overflow}}

  (the holder has already RST'd the upstream stream and released the slot when
  that fires). Sends for an already-released stream are dropped silently — the
  release was itself announced via `{:rst_stream, _}` / END_STREAM events.
  """
  @spec send_data_async(stream_handle(), iodata(), boolean()) :: :ok
  def send_data_async(%{holder: holder, upstream_stream_id: sid}, bytes, end_stream? \\ false) do
    GenServer.cast(holder, {:send_data_async, sid, IO.iodata_to_binary(bytes), end_stream?})
  end

  @doc """
  Acknowledge that `nbytes` of previously dispatched DATA on this stream have
  been written (or queued under a hard bound) toward the inbound side.

  Receive-side backpressure: `handle_frame({:data, …})` no longer credits the
  upstream on receipt — WINDOW_UPDATE crediting only advances over ACKED
  bytes, so a slow inbound consumer stalls the upstream at the advertised
  windows (~4 MiB per stream, a multiple of that per connection — see
  `conn_window_target_for/1`) instead of
  growing the consumer's mailbox without bound. Consumers MUST call this after
  each successful inbound write of dispatched bytes; bytes still unacked when
  a stream is released are folded into the connection-level accounting by
  `release_stream/3`. Cast — never blocks the consumer.
  """
  @spec ack_recv(stream_handle(), non_neg_integer()) :: :ok
  def ack_recv(handle, nbytes)

  def ack_recv(_handle, 0), do: :ok

  def ack_recv(%{holder: holder, upstream_stream_id: sid}, nbytes)
      when is_integer(nbytes) and nbytes > 0 do
    GenServer.cast(holder, {:ack_recv, sid, nbytes})
  end

  @doc """
  `ack_recv/2` for several streams of one holder in one cast:
  `[{upstream_stream_id, nbytes}]`. For an owner that wrote what one read
  carried for several of its streams together (`open_stream/4`'s
  `:batch_events`).
  """
  @spec ack_recv_many(pid(), [{pos_integer(), pos_integer()}]) :: :ok
  def ack_recv_many(_holder, []), do: :ok

  def ack_recv_many(holder, acks) when is_list(acks),
    do: GenServer.cast(holder, {:ack_recv_many, acks})

  @doc """
  Send trailers on a stream as a HEADERS frame with END_STREAM. The
  request side closes; no further `send_data` permitted.
  """
  @spec send_trailers(stream_handle(), [{binary(), binary()}]) :: :ok | {:error, term()}
  def send_trailers(%{holder: holder, upstream_stream_id: sid}, trailers)
      when is_list(trailers) do
    GenServer.call(holder, {:send_trailers, sid, trailers}, 30_000)
  catch
    :exit, reason ->
      Logger.warning("[H2ConnectionHolder] send_trailers call exited: #{inspect(reason)}")
      {:error, {:holder_unavailable, exit_call_reason(reason)}}
  end

  # Strip GenServer.call's `{reason, {GenServer, :call, args}}` wrapper so the
  # error tuple carries `:noproc`/`:normal`/... rather than the full MFA echo.
  defp exit_call_reason({reason, {GenServer, :call, _args}}), do: reason
  defp exit_call_reason(reason), do: reason

  @doc "Send RST_STREAM with the given error code. Releases the stream slot."
  @spec reset_stream(stream_handle(), non_neg_integer()) :: :ok
  def reset_stream(%{holder: holder, upstream_stream_id: sid}, error_code) do
    GenServer.cast(holder, {:reset_stream, sid, error_code})
  end

  @doc "Holder load — used by the registry's least-loaded selection."
  @spec capacity(pid()) :: {:ok, capacity_info()}
  def capacity(holder), do: GenServer.call(holder, :capacity, 5_000)

  @doc """
  Activate the upstream socket. Used by callers that pass
  `defer_activate: true` to `start_link/1` so they can transfer
  controlling-process ownership of the socket to the holder before any
  `{:tcp, _, _}`/`{:ssl, _, _}` messages start flowing.
  """
  @spec activate(pid()) :: :ok | {:error, term()}
  def activate(holder), do: GenServer.call(holder, :activate, 5_000)

  ## ── GenServer callbacks ─────────────────────────────────────────────────

  @impl true
  def init(opts) do
    upstream_socket = Keyword.fetch!(opts, :upstream_socket)
    tenant_id = Keyword.get(opts, :tenant_id)
    host = Keyword.get(opts, :host)
    port = Keyword.get(opts, :port)
    scheme = Keyword.get(opts, :scheme, :https)
    idle_close_ms = Keyword.get(opts, :idle_close_ms, @default_idle_close_ms)
    peer_settings = Keyword.get(opts, :peer_settings, [])

    # Trap exits so terminate/2 runs (and broadcasts {:closed, _} to live
    # stream callers) when the supervisor shuts us down (stop_tenant /
    # pool recreation) — otherwise callers stall until their recv timeouts.
    Process.flag(:trap_exit, true)

    Alternera.ScopedEnv.adopt_callers(Keyword.get(opts, :callers, []))

    defer_activate = Keyword.get(opts, :defer_activate, false)
    transport = socket_transport(upstream_socket)

    activate_result =
      if defer_activate, do: :ok, else: set_active(upstream_socket, transport)

    case activate_result do
      :ok ->
        # Register in the holder registry only once the upstream socket is
        # armed for reads. On the defer_activate path the socket is NOT yet
        # active here, so registration is postponed to handle_call(:activate)
        # — otherwise a concurrent acquire/5 fast-path caller could discover
        # this holder and open_stream on a socket that can't yet deliver
        # response frames (the H2-in → H2-out concurrent-burst hang). The
        # :registry_key is set by acquire/5; tests calling start_link omit it.
        registry_key = Keyword.get(opts, :registry_key)

        peer_max_concurrent_streams =
          peer_setting(peer_settings, :max_concurrent_streams) ||
            @default_max_concurrent_streams

        # What selection reads instead of calling this process: see
        # `publish_load/1`.
        load = new_load(0, peer_max_concurrent_streams, false)

        registered? =
          if defer_activate, do: false, else: register_holder(registry_key, load)

        :telemetry.execute(
          [:alternera, :streaming, :h2_holder, :init],
          %{system_time: System.system_time()},
          %{tenant_id: tenant_id, host: host, port: port, scheme: scheme, holder_pid: self()}
        )

        state = %{
          upstream_socket: upstream_socket,
          upstream_transport: transport,
          tenant_id: tenant_id,
          host: host,
          port: port,
          scheme: scheme,
          codec: H2HpackCodecPair.new(4096, 4096),
          # 1st arg: peer's initial window (overwritten by its SETTINGS via
          # apply_settings below). 2nd arg: OUR advertised initial stream
          # recv window — RFC default unless the production acquire path
          # threads the connector's advertised value through.
          flow:
            @rfc_default_window
            |> H2FlowControl.new(
              Keyword.get(opts, :local_initial_window_size, @rfc_default_window)
            )
            |> H2FlowControl.pace_stream_credit(),
          router: seed_router(Keyword.get(opts, :init_router_bytes, <<>>)),
          # upstream id allocator: odd ids per RFC 7540 §5.1.1
          next_upstream_id: 1,
          # %{upstream_stream_id => stream_record()}
          streams: %{},
          # %{caller_monitor_ref => upstream_stream_id} — for caller-death cleanup
          caller_monitors: %{},
          # What the upstream may send that makes us write or moves nothing
          # along (PING, SETTINGS, empty DATA, PRIORITY, …); see
          # `charge_control_frames/2`. Tests lower it through `opts`.
          control_frames: H2ControlFrameAllowance.new(opts),
          # Streams this holder closed before the upstream ended them, and how
          # many HEADERS still in flight each may yet bring uncounted (see
          # `late_headers/2`).
          locally_closed: %{},
          # The socket data waiting in the mailbox, measured when the mailbox
          # is long (see `check_mailbox/1`). Tests lower the two limits.
          mailbox_bytes_limit: Keyword.get(opts, :mailbox_bytes_limit, @mailbox_bytes_limit),
          mailbox_check_len: Keyword.get(opts, :mailbox_check_len, @mailbox_check_len),
          mailbox_checked: {0, System.monotonic_time(:millisecond)},
          peer_max_concurrent_streams: peer_max_concurrent_streams,
          load: load,
          peer_max_frame_size:
            peer_setting(peer_settings, :max_frame_size) || @default_max_frame_size,
          peer_initial_window_size:
            peer_setting(peer_settings, :initial_window_size) || @rfc_default_window,
          # GOAWAY drain state
          draining?: false,
          peer_last_stream_id: nil,
          # `close_when_idle/1` (pool recreation): GOAWAY + stop as soon as
          # the stream map is empty instead of waiting for the idle timer.
          close_when_idle?: false,
          # Upstream GOAWAY error-code name, recorded on the
          # outbound_connections row at terminate (set-once).
          goaway_error_code: nil,
          # Last-known kernel byte counters, refreshed on every idle-timer
          # re-arm (i.e. on activity). terminate/2 falls back to this when
          # the socket is already dead (upstream closed first) — otherwise
          # those connections would record 0 bytes.
          byte_stats_snapshot: %{},
          # idle-close
          idle_close_ms: idle_close_ms,
          idle_timer_ref: nil,
          # ConnectionRecorder outbound row id; set by spawn_new_holder
          # before we start. Used by terminate/2 to mark the row closed.
          # Holders started directly via start_link (tests) leave this nil.
          outbound_record_id: Keyword.get(opts, :outbound_record_id),
          # The connection's key exchange, handed to each stream (`handle`).
          key_exchange: Keyword.get(opts, :key_exchange),
          # Stream count tally for the close record's request_count stat.
          streams_total: 0,
          # Registry bookkeeping: hold the key and whether we've published
          # ourselves yet, so registration happens exactly once and only
          # after the socket is armed (see handle_call(:activate)).
          registry_key: registry_key,
          registered?: registered?,
          # Set once broadcast_close/2 has notified live stream callers, so
          # orderly close paths followed by terminate/2 don't double-notify.
          close_broadcast?: false,
          # Whether to grow the connection-level receive window at activation
          # (production acquire path sets this; loopback/test callers don't).
          grow_conn_window?: Keyword.get(opts, :grow_conn_window, false),
          # Connection-level receive-window growth target. The acquire path
          # passes the adaptive value it sampled at connection establishment;
          # fixed for the holder's lifetime. Defaults to 4 MiB for direct
          # start_link callers (tests); clamped defensively to the same cap.
          conn_window_target:
            normalize_conn_window_target(Keyword.get(opts, :conn_window_target)),
          # W5.4: running total of window-blocked `pending` bytes across all
          # streams, checked against the per-holder aggregate ceiling in
          # do_send_data/4. Exact bookkeeping: incremented where a stream's
          # pending grows, decremented on drain and on stream release.
          pending_send_total: 0,
          # Response DATA batching (`deliver_data/4`): whether it is on,
          # whether a socket read is being worked through, and the streams
          # holding DATA of that read for their owners.
          batch_rx?: Application.get_env(:alternera, :h2_read_batching, true),
          in_read?: false,
          rx_dirty: [],
          # Frames not yet written to the upstream (`queue_frame/2`): the
          # iodata, how many, their bytes, the messages handled since the
          # first, and the `:data_sent` reports owed once they are written.
          out: [],
          out_frames: 0,
          out_bytes: 0,
          out_messages: 0,
          out_reports: [],
          # Overridable for tests only — production always uses the default.
          max_pending_send_total:
            Keyword.get(opts, :max_pending_send_total, @max_pending_send_total),
          # The per-stream cap: the `:h2_max_pending_send_per_stream` app
          # setting shared with `H2HolderCodec` (tests lower it), else 16 MiB.
          max_pending_send_per_stream:
            Application.get_env(
              :alternera,
              :h2_max_pending_send_per_stream,
              @max_pending_send_per_stream
            )
        }

        # Apply initial-window-size from peer's SETTINGS, then add any
        # connection-level send-window credit the connector recovered from the
        # SETTINGS batch (the WINDOW_UPDATE(0) that would otherwise be lost).
        flow =
          state.flow
          |> H2FlowControl.apply_settings(%{initial_window_size: state.peer_initial_window_size})
          |> add_conn_send(Keyword.get(opts, :init_conn_send_extra, 0))

        # Apply the peer's INITIAL SETTINGS_HEADER_TABLE_SIZE to our encoder.
        # A peer advertising < 4096 (some stacks send 0) in its handshake
        # SETTINGS would otherwise have us encode against a 4096-entry table
        # its decoder can't hold → GOAWAY(COMPRESSION_ERROR) on the first
        # dynamic-table reference. apply_settings/2 touches the encoder only.
        codec =
          case peer_setting(peer_settings, :header_table_size) do
            size when is_integer(size) ->
              H2HpackCodecPair.apply_settings(state.codec, %{header_table_size: size})

            _ ->
              state.codec
          end

        state = %{state | flow: flow, codec: codec} |> arm_idle_timer()

        # W8.5: replay complete frames the peer batched after its handshake
        # SETTINGS (recovered by the connector) through the normal frame
        # handling — a PING gets its ACK, a GOAWAY marks the holder
        # draining, a WINDOW_UPDATE credits the send window. No consumers
        # exist yet, so stream-level effects are no-ops by construction.
        state =
          opts
          |> Keyword.get(:init_pending_frames, [])
          |> Enum.reduce(state, fn frame, acc -> handle_frame(frame, acc) end)

        {:ok, write_queued(state)}

      {:error, reason} ->
        :telemetry.execute(
          [:alternera, :streaming, :h2_holder, :init_failed],
          %{system_time: System.system_time()},
          %{
            tenant_id: tenant_id,
            host: host,
            port: port,
            scheme: scheme,
            reason: reason
          }
        )

        {:stop, {:activate_failed, reason}}
    end
  end

  # A crash report and `:sys.get_status/1` print the state and the message
  # at hand. The header compression tables hold the last requests'
  # credentials, and the streams, the unread bytes and the frames to write
  # hold the traffic itself: only what describes the connection is kept.
  @described [
    :tenant_id,
    :host,
    :port,
    :scheme,
    :next_upstream_id,
    :draining?,
    :peer_last_stream_id,
    :close_when_idle?,
    :goaway_error_code,
    :streams_total,
    :outbound_record_id,
    :pending_send_total,
    :out_frames,
    :out_bytes
  ]

  @impl true
  def format_status(status) do
    LogSafe.status(status, fn
      %{streams: streams} = state ->
        state |> Map.take(@described) |> Map.put(:open_streams, map_size(streams))

      state ->
        state
    end)
  end

  @impl true
  def handle_call(message, from, state), do: message |> on_call(from, state) |> write_when_idle()

  defp on_call({:open_stream, caller, headers, end_stream?, stream_opts}, _from, state) do
    # A holder is shared by key and outlives the acquire that started it, so it
    # takes on the chain of the stream it is now serving. `$callers` hand-off
    # for tests: a no-op outside the test build (see `Alternera.ScopedEnv`).
    Alternera.ScopedEnv.adopt_callers(Alternera.ScopedEnv.callers_of(caller))

    cond do
      state.draining? ->
        {:reply, {:error, :goaway}, state}

      map_size(state.streams) >= state.peer_max_concurrent_streams ->
        {:reply, {:error, :no_capacity}, state}

      true ->
        # do_open_stream cannot fail: oversized header blocks are split into
        # HEADERS + CONTINUATION instead of erroring (RFC 7540 §6.10).
        {:ok, handle, new_state} =
          do_open_stream(state, caller, headers, end_stream?, stream_opts)

        {:reply, {:ok, handle}, cancel_idle_timer(new_state)}
    end
  end

  defp on_call({:send_data, sid, bytes, end_stream?}, _from, state) do
    case Map.fetch(state.streams, sid) do
      {:ok, _stream} ->
        case do_send_data(state, sid, bytes, end_stream?) do
          {:ok, new_state} ->
            {:reply, :ok, maybe_mark_request_done(new_state, sid, end_stream?)}

          {:error, reason, new_state} ->
            {:reply, {:error, reason}, new_state}
        end

      :error ->
        {:reply, {:error, :no_such_stream}, state}
    end
  end

  defp on_call({:send_trailers, sid, trailers}, _from, state) do
    case Map.fetch(state.streams, sid) do
      {:ok, _stream} ->
        # do_send_trailers cannot fail: oversized blocks split into
        # CONTINUATION frames; window-blocked streams queue the trailers.
        # Trailers are the terminal frame of the request → request half done.
        {:ok, new_state} = do_send_trailers(state, sid, trailers)
        {:reply, :ok, maybe_mark_request_done(new_state, sid, true)}

      :error ->
        {:reply, {:error, :no_such_stream}, state}
    end
  end

  defp on_call(:capacity, _from, state) do
    info = %{
      open_streams: map_size(state.streams),
      max_streams: state.peer_max_concurrent_streams,
      draining?: state.draining?
    }

    {:reply, {:ok, info}, state}
  end

  defp on_call(:activate, _from, state) do
    case set_active(state.upstream_socket, state.upstream_transport) do
      :ok ->
        # Socket is now armed for reads — safe to publish in the registry.
        # Guard against double-registration if activate/1 is ever called twice.
        state =
          if state.registered?,
            do: state,
            else: %{state | registered?: register_holder(state.registry_key, state.load)}

        state = maybe_grow_conn_window(state)

        {:reply, :ok, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  # Defensive catch-all: an unmatched call would otherwise FunctionClauseError
  # and kill the shared upstream connection for every multiplexed stream on it.
  defp on_call(msg, _from, state) do
    Logger.warning("[H2ConnectionHolder] unexpected call: #{inspect(msg)}")
    {:reply, {:error, :unexpected_call}, state}
  end

  # W5.4: connection recv-window target for a given per-stream target — a
  # multiple, so one stalled consumer can't pin the whole shared window,
  # capped at @max_conn_window_target. Public (`@doc false`) so the unit test
  # can pin the sizing without a real upstream connect.
  @doc false
  @spec conn_window_target_for(pos_integer()) :: pos_integer()
  def conn_window_target_for(stream_target)
      when is_integer(stream_target) and stream_target > 0 do
    min(stream_target * @conn_window_stream_multiple, @max_conn_window_target)
  end

  # Grow the connection-level receive window to the per-connection target by
  # sending a connection WINDOW_UPDATE(0, …) right after activation. See
  # `conn_window_target_for/1` and `:conn_window_target` in init/1.
  defp maybe_grow_conn_window(%{grow_conn_window?: true} = state) do
    increment = state.conn_window_target - state.flow.connection_recv

    if increment > 0 do
      state = queue_frame(state, encode_window_update(0, increment))

      flow =
        state.flow
        |> H2FlowControl.grow_connection_recv(increment)
        |> pace_connection_credit(state.conn_window_target)

      %{state | flow: flow}
    else
      state
    end
  end

  defp maybe_grow_conn_window(state), do: state

  defp pace_connection_credit(flow, window) do
    if Application.get_env(:alternera, :h2_paced_connection_credit, true),
      do: H2FlowControl.pace_connection_credit(flow, window),
      else: flow
  end

  # Defensive normalization of the `:conn_window_target` opt — the acquire
  # path passes `conn_window_target_for/1` of a connector-clamped stream
  # target, so anything outside (0, @max_conn_window_target] here is a
  # programming error on a direct start_link path.
  defp normalize_conn_window_target(nil), do: conn_window_target_for(@stream_window_target)

  defp normalize_conn_window_target(target)
       when is_integer(target) and target > 0 and target <= @max_conn_window_target,
       do: target

  defp normalize_conn_window_target(target) do
    Logger.warning(
      "[H2ConnectionHolder] unexpected conn_window_target #{inspect(target)} — " <>
        "using default #{conn_window_target_for(@stream_window_target)}"
    )

    conn_window_target_for(@stream_window_target)
  end

  # Publish this holder in the H2 holder registry. Returns true once
  # registered, false when there is no key (holders started directly via
  # start_link in tests). Must be called from the holder process and only
  # after the upstream socket is active.
  defp register_holder(nil, _load), do: false

  defp register_holder(key, load) do
    # Don't crash an already-established holder if registration loses a race
    # (two holders briefly racing for the same key): a bare `{:ok, _} =` match
    # would raise MatchError and tear down a live upstream connection, inviting
    # a restart loop. On a duplicate we simply run unregistered — this holder
    # still serves the inbound connection it was started for and idle-closes;
    # future callers discover the winner.
    case Registry.register(Alternera.Proxy.Streaming.H2HolderRegistry, key, load) do
      {:ok, _} ->
        true

      {:error, {:already_registered, _}} ->
        Logger.warning(
          "[H2ConnectionHolder] registry key #{inspect(key)} already registered — " <>
            "running unregistered"
        )

        false

      {:error, reason} ->
        Logger.error(
          "[H2ConnectionHolder] registry registration failed for #{inspect(key)}: #{inspect(reason)}"
        )

        false
    end
  end

  # Seed the frame router with partial-frame bytes the connector over-read past
  # SETTINGS (pending/1 returns only an incomplete remainder, so feeding it
  # yields no frames — just primes the buffer for the next socket read).
  defp seed_router(<<>>), do: H2FrameRouter.new()

  defp seed_router(bytes) do
    case H2FrameRouter.feed(H2FrameRouter.new(), bytes) do
      {:ok, _frames, router} ->
        router

      {:error, reason} ->
        # W8.9 made malformed control frames a feed error — an incomplete
        # remainder can't normally trip it, but if the upstream handed the
        # connector garbage past SETTINGS, don't crash holder init; start
        # with a clean router (the connection will surface the error on the
        # next read) and log the drop.
        Logger.warning(
          "[H2ConnectionHolder] dropping unparseable connector remainder " <>
            "(#{byte_size(bytes)} bytes): #{inspect(reason)}"
        )

        H2FrameRouter.new()
    end
  end

  # Add connection-level send-window credit recovered by the connector.
  defp add_conn_send(flow, extra) when is_integer(extra) and extra > 0 do
    case H2FlowControl.apply_window_update(flow, 0, extra) do
      {:ok, new_flow} -> new_flow
      {:error, _} -> flow
    end
  end

  defp add_conn_send(flow, _extra), do: flow

  @impl true
  def handle_cast(message, state), do: message |> on_cast(state) |> write_when_idle()

  defp on_cast({:reset_stream, sid, error_code}, state) do
    case Map.fetch(state.streams, sid) do
      {:ok, _stream} ->
        state = queue_frame(state, encode_rst_stream(sid, error_code))
        new_state = release_stream(state, sid, {:rst, error_code})
        {:noreply, new_state}

      :error ->
        {:noreply, state}
    end
  end

  defp on_cast({:send_data_async, sid, bytes, end_stream?}, state) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{caller: caller, ref: ref}} ->
        case do_send_data(state, sid, bytes, end_stream?) do
          {:ok, new_state} ->
            {:noreply, maybe_mark_request_done(new_state, sid, end_stream?)}

          {:error, reason, new_state} ->
            # do_send_data already RST'd upstream and released the slot; a
            # cast has no reply channel, so push the failure on the stream's
            # event channel (caller/ref captured before the release).
            send(caller, {:h2_stream, ref, {:send_error, reason}})
            {:noreply, new_state}
        end

      :error ->
        # Stream already released (END_STREAM / RST / GOAWAY) — the release
        # was announced to the owner via its own event; drop the bytes.
        {:noreply, state}
    end
  end

  defp on_cast({:ack_recv, sid, nbytes}, state) do
    # Consumer confirmed `nbytes` were written toward the inbound side —
    # advance the credit accounting and flush any WINDOW_UPDATE the threshold
    # logic now owes (connection scope first, then the stream's). Acks for a
    # released stream no-op inside H2FlowControl (its unacked count was
    # folded into the connection accounting by release_stream/3).
    state = %{state | flow: H2FlowControl.ack_recv(state.flow, sid, nbytes)}
    {:noreply, state |> maybe_send_window_update(0) |> maybe_send_window_update(sid)}
  end

  defp on_cast({:ack_recv_many, acks}, state) do
    # `{:ack_recv, _, _}` for each stream, then the connection's
    # WINDOW_UPDATE once and each stream's.
    flow =
      Enum.reduce(acks, state.flow, fn {sid, nbytes}, flow ->
        H2FlowControl.ack_recv(flow, sid, nbytes)
      end)

    state = maybe_send_window_update(%{state | flow: flow}, 0)

    {:noreply,
     Enum.reduce(acks, state, fn {sid, _nbytes}, state -> maybe_send_window_update(state, sid) end)}
  end

  defp on_cast(:close_when_idle, state) do
    # Retired by a pool recreation: drop out of selection now and close as
    # soon as nothing is in flight. An already idle holder closes at once
    # (`:idle_close` sends GOAWAY(NO_ERROR) and stops when no stream is open).
    state = publish_load(%{state | close_when_idle?: true, draining?: true})
    if map_size(state.streams) == 0, do: send(self(), :idle_close)
    {:noreply, state}
  end

  # Defensive catch-all — same rationale as the handle_call catch-all above.
  defp on_cast(msg, state) do
    Logger.warning("[H2ConnectionHolder] unexpected cast: #{inspect(msg)}")
    {:noreply, state}
  end

  ## ── socket data ─────────────────────────────────────────────────────────

  @impl true
  def handle_info(message, state), do: message |> on_info(state) |> write_when_idle()

  defp on_info({tag, sock, data}, %{upstream_socket: sock} = state)
       when tag in [:tcp, :ssl] do
    state = check_mailbox(state)

    case feed_unless_closing(state, data) do
      :closing ->
        {:stop, :normal, state}

      {:ok, frames, new_router} ->
        {empty_continuations, new_router} = H2FrameRouter.take_empty_continuations(new_router)

        state =
          %{state | router: new_router, in_read?: state.batch_rx?}
          |> charge_control_frames(empty_continuations)

        # Stop processing the batch as soon as a fatal frame sets `closing?`.
        # A HPACK decode error / unsupported CONTINUATION already sent GOAWAY,
        # broadcast_close'd every caller, and may have left the HPACK codec in a
        # corrupted state — running the remaining frames in the same TCP batch
        # through handle_frame/2 would dispatch to callers already told the
        # connection is gone (double-RST) or decode against the poisoned codec.
        state =
          Enum.reduce_while(frames, state, fn frame, acc ->
            if Map.get(acc, :closing?, false) do
              {:halt, acc}
            else
              {:cont, handle_upstream_frame(frame, acc)}
            end
          end)

        # What this read carried for each stream goes to its owner now.
        state = flush_all_rx(%{state | in_read?: false})

        # A fatal frame already sent GOAWAY + broadcast_close and set `closing?`.
        # Stop the holder instead of reading on — otherwise it would zombie,
        # keep reading a connection every caller was already told is gone,
        # and hold stream slots until the idle timer. The socket is
        # `active: true` (see `set_active/2`): nothing to re-arm.
        if Map.get(state, :closing?, false) do
          {:stop, :normal, state}
        else
          {:noreply, state}
        end

      {:error, reason} ->
        Logger.warning("[H2ConnectionHolder] frame parse error: #{inspect(reason)}")
        state = queue_frame(state, encode_goaway(0, protocol_error_code()))
        state = broadcast_close(state, {:protocol_error, reason})
        {:stop, :normal, state}
    end
  end

  defp on_info({tag, sock}, %{upstream_socket: sock} = state)
       when tag in [:tcp_closed, :ssl_closed] do
    Logger.debug("[H2ConnectionHolder] upstream closed")
    state = state |> drop_queued() |> broadcast_close(:upstream_closed)
    {:stop, :normal, state}
  end

  defp on_info({tag, sock, reason}, %{upstream_socket: sock} = state)
       when tag in [:tcp_error, :ssl_error] do
    Logger.warning("[H2ConnectionHolder] upstream transport error: #{inspect(reason)}")
    state = state |> drop_queued() |> broadcast_close({:transport_error, reason})
    {:stop, :normal, state}
  end

  defp on_info({:DOWN, mref, :process, _pid, _reason}, state) do
    case Map.fetch(state.caller_monitors, mref) do
      {:ok, sid} ->
        # Caller died mid-stream — RST upstream and release.
        state =
          if Map.has_key?(state.streams, sid),
            do: queue_frame(state, encode_rst_stream(sid, @h2_cancel)),
            else: state

        new_state = release_stream(state, sid, :caller_down)
        {:noreply, new_state}

      :error ->
        {:noreply, state}
    end
  end

  defp on_info(:idle_close, state) do
    if map_size(state.streams) == 0 do
      Logger.debug("[H2ConnectionHolder] idle close, sending GOAWAY")
      state = queue_frame(state, encode_goaway(0, @h2_no_error))

      :telemetry.execute(
        [:alternera, :streaming, :h2_holder, :goaway, :send],
        %{system_time: System.system_time()},
        %{
          tenant_id: state.tenant_id,
          host: state.host,
          port: state.port,
          scheme: state.scheme,
          holder_pid: self(),
          reason: :idle_close
        }
      )

      state = write_queued(state)
      close_socket(state)
      {:stop, :normal, state}
    else
      {:noreply, arm_idle_timer(state)}
    end
  end

  # The zero timeout of `write_when_idle/1`: nothing else is waiting. It is the
  # only GenServer timeout this process may use: another one would arrive here
  # too, and every callback's return replaces it. A timer that means something
  # else is a `Process.send_after/3` with a message of its own, as `:idle_close`.
  defp on_info(:timeout, state), do: {:noreply, write_queued(state)}

  defp on_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    # Tell live stream callers the connection is gone so they fail fast
    # instead of stalling until their recv timeouts. broadcast_close/2 is
    # idempotent — close paths that already broadcast (parse error, upstream
    # closed, transport error, fatal frame) are not double-notified.
    state = broadcast_close(state, :holder_terminated)

    # The GOAWAY that says why, or whatever else was still queued. Not after a
    # crash: this is then the state from before the callback that failed, and
    # what it has queued may have been written since.
    state = if close_reason_atom(reason) == :normal, do: write_queued(state), else: state

    # Wire byte counters live in the kernel per socket — must be read
    # BEFORE close_socket/1. When the socket is already dead (upstream
    # closed first), fall back to the activity-time snapshot.
    live_byte_stats =
      ConnectionRecorder.socket_byte_stats(
        state.upstream_socket,
        state.upstream_transport
      )

    byte_stats =
      if map_size(live_byte_stats) > 0,
        do: live_byte_stats,
        else: state.byte_stats_snapshot

    extra_stats = Map.put(byte_stats, :goaway_error_code, state.goaway_error_code)

    close_socket(state)

    record_outbound_close(
      state.outbound_record_id,
      state.tenant_id,
      close_reason_atom(reason),
      state.streams_total,
      extra_stats
    )

    :telemetry.execute(
      [:alternera, :streaming, :h2_holder, :terminate],
      %{system_time: System.system_time()},
      %{
        tenant_id: state.tenant_id,
        host: state.host,
        port: state.port,
        scheme: state.scheme,
        holder_pid: self(),
        open_streams: map_size(state.streams)
      }
    )

    :ok
  end

  defp close_reason_atom(:normal), do: :normal
  defp close_reason_atom(:shutdown), do: :normal
  defp close_reason_atom({:shutdown, _}), do: :normal
  defp close_reason_atom(_), do: :error

  ## ── frame handling ──────────────────────────────────────────────────────

  defp accept_data(state, sid, end_stream?, payload, flow_size) do
    # `flow_size` (Pad Length + Data + Padding) is what the upstream debited
    # from its send window per RFC 7540 §6.9.1; credit it back, not the
    # unpadded `byte_size(payload)`, or a padded upstream stalls after it has
    # sent ~a full window of cumulative padding.
    state =
      cond do
        flow_size == 0 ->
          state

        Map.has_key?(state.streams, sid) ->
          # Receive-side backpressure: record the bytes as dispatched-but-
          # unacked. WINDOW_UPDATE crediting happens in
          # `handle_cast({:ack_recv, …})` once the consumer confirms the
          # bytes were written (or bounded-queued) toward the inbound side.
          # Crediting on receipt decoupled the upstream's send rate from
          # consumer consumption — a fast upstream + slow inbound client
          # grew the consumer's mailbox/queues without bound (OOM risk).
          %{state | flow: H2FlowControl.record_recv_unacked(state.flow, sid, flow_size)}

        true ->
          # DATA racing our own RST_STREAM: the stream is gone, no consumer
          # will ever ack these bytes — credit the shared connection window
          # immediately so it can't leak (stream-level accounting is moot).
          flow = H2FlowControl.record_recv_orphan(state.flow, flow_size)
          maybe_send_window_update(%{state | flow: flow}, 0)
      end

    state = deliver_data(state, sid, payload, end_stream?)

    if end_stream? do
      release_stream_after_end(state, sid)
    else
      state
    end
  end

  # A frame off the socket: charged to the control-frame allowance first when
  # it is one the allowance counts, then handled unless that ended the
  # connection. Frames replayed at init are the connector's handshake batch
  # and go straight to `handle_frame/2`.
  defp handle_upstream_frame(frame, state) do
    {counts?, state} = counts_frame(frame, state)
    state = if counts?, do: charge_control_frames(state, 1), else: state

    if Map.get(state, :closing?, false), do: state, else: handle_frame(frame, state)
  end

  # Whether the allowance counts `frame`. Beyond what the allowance knows by
  # the frame alone, the holder counts what its own state shows to carry no
  # progress: a GOAWAY after the first (each is a log line, a telemetry event
  # and a message to every stream owner), and HEADERS a stream has no use for
  # (each is an HPACK decode, and on an open stream a message to its owner
  # that the owner relays to its client).
  defp counts_frame({:goaway, _last_id, _code, _debug}, %{draining?: true} = state),
    do: {true, state}

  defp counts_frame({:headers, sid, end_stream?, _end_headers?, _block}, state) do
    case state.streams do
      %{^sid => _stream} when end_stream? ->
        {false, state}

      %{^sid => stream} ->
        heads = Map.get(stream, :heads, 0) + 1
        state = %{state | streams: Map.put(state.streams, sid, Map.put(stream, :heads, heads))}
        {heads > @max_stream_heads, state}

      _ ->
        late_headers(state, sid)
    end
  end

  defp counts_frame(frame, state) do
    never_opened? = &never_opened?(state, &1)

    {H2ControlFrameAllowance.counts?(frame, never_opened?) or
       H2ControlFrameAllowance.upstream_counts?(frame, never_opened?), state}
  end

  # HEADERS for a stream this holder does not hold. Those that crossed our
  # own RST_STREAM are the upstream's right to send, so a stream the holder
  # closed first takes a few uncounted (`release_stream/3` remembers it);
  # any other is counted. All of them are still decoded, to keep the HPACK
  # table in step.
  defp late_headers(state, sid) do
    case state.locally_closed do
      %{^sid => 1} ->
        {false, %{state | locally_closed: Map.delete(state.locally_closed, sid)}}

      %{^sid => left} ->
        {false, %{state | locally_closed: Map.put(state.locally_closed, sid, left - 1)}}

      _ ->
        {true, state}
    end
  end

  # The upstream ended these streams itself: it has nothing more to send on
  # them.
  defp remember_locally_closed(state, _sid, :end_stream), do: state
  defp remember_locally_closed(state, _sid, {:peer_rst, _code}), do: state

  defp remember_locally_closed(state, sid, _reason) do
    closed = Map.put(state.locally_closed, sid, @late_headers_per_stream)

    closed =
      if map_size(closed) > @max_locally_closed,
        do: Map.delete(closed, closed |> Map.keys() |> Enum.min()),
        else: closed

    %{state | locally_closed: closed}
  end

  # A read is not fed to the router once the mailbox check has ended the
  # connection.
  defp feed_unless_closing(%{closing?: true}, _data), do: :closing
  defp feed_unless_closing(state, data), do: H2FrameRouter.feed(state.router, data)

  # The socket is `active: true`, so nothing stops the upstream sending
  # faster than this process handles. DATA is held to the receive windows and
  # most other frames to the control-frame allowance, but both are enforced
  # when a frame is handled, which is after it has waited here: and
  # WINDOW_UPDATE for the connection or an open stream is counted by neither.
  # So the mailbox itself is bounded. A length says little (a message is one
  # socket read, a few bytes or 64 KiB, and callers' casts wait here too), so
  # past `mailbox_check_len` messages the socket data among them is summed,
  # and past `mailbox_bytes_limit` the connection ends. Timers, `:DOWN`s and
  # callers' resets wait behind that data, so nothing else would end it.
  defp check_mailbox(state) do
    {:message_queue_len, len} = Process.info(self(), :message_queue_len)
    {last_len, last_at} = state.mailbox_checked

    if len >= state.mailbox_check_len do
      now = System.monotonic_time(:millisecond)

      if len >= 2 * last_len or now - last_at >= @mailbox_check_interval_ms do
        measure_mailbox(%{state | mailbox_checked: {len, now}}, len)
      else
        state
      end
    else
      if last_len == 0, do: state, else: %{state | mailbox_checked: {0, last_at}}
    end
  end

  defp measure_mailbox(%{upstream_socket: sock} = state, len) do
    {:messages, messages} = Process.info(self(), :messages)

    bytes =
      Enum.reduce(messages, 0, fn
        {tag, ^sock, data}, sum when tag in [:tcp, :ssl] and is_binary(data) ->
          sum + byte_size(data)

        _other, sum ->
          sum
      end)

    if bytes > state.mailbox_bytes_limit do
      Logger.error(
        "[H2ConnectionHolder] upstream #{inspect(state.host)}:#{inspect(state.port)} sent " <>
          "#{bytes} bytes (#{len} messages waiting) faster than they are handled, past the " <>
          "#{state.mailbox_bytes_limit} its receive windows allow — " <>
          "GOAWAY(ENHANCE_YOUR_CALM), closing #{map_size(state.streams)} stream(s)"
      )

      state = queue_frame(state, encode_goaway(0, @h2_enhance_your_calm))

      state
      |> broadcast_close({:protocol_error, :mailbox_flood})
      |> Map.put(:closing?, true)
    else
      state
    end
  end

  # A stream id this holder has not opened: ours are odd and allocated in
  # order, so an even id or one at or past `next_upstream_id` is idle.
  defp never_opened?(state, sid),
    do: rem(sid, 2) == 0 or sid >= state.next_upstream_id

  # Nothing else bounds these frames: DATA is held to the receive windows we
  # grant, but every PING and SETTINGS makes us write an ACK, and an empty
  # DATA, a PRIORITY or a WINDOW_UPDATE for a stream never opened costs a parse
  # and a dispatch for nothing, as do the frames `counts_frame/2` adds (a
  # PUSH_PROMISE, an ACK, a repeated GOAWAY, HEADERS no stream has a use
  # for). The forward door dials arbitrary origins, so
  # past the allowance the upstream is told GOAWAY(ENHANCE_YOUR_CALM) and the
  # connection ends with every stream on it.
  defp charge_control_frames(state, count) do
    case H2ControlFrameAllowance.charge(state.control_frames, count) do
      {:ok, allowance} ->
        %{state | control_frames: allowance}

      :spent ->
        Logger.error(
          "[H2ConnectionHolder] upstream #{inspect(state.host)}:#{inspect(state.port)} sent more " <>
            "PING/SETTINGS/PUSH_PROMISE/GOAWAY/empty or unwanted frames than the allowance of " <>
            "#{H2ControlFrameAllowance.describe(state.control_frames)} — " <>
            "GOAWAY(ENHANCE_YOUR_CALM), closing #{map_size(state.streams)} stream(s)"
        )

        state = queue_frame(state, encode_goaway(0, @h2_enhance_your_calm))

        state
        |> broadcast_close({:protocol_error, :control_frame_flood})
        |> Map.put(:closing?, true)
    end
  end

  # The router reassembles CONTINUATION sequences internally, so every
  # :headers frame it emits carries a complete header block (end_headers
  # always true); bare/interleaved CONTINUATION surfaces as a feed/2 error
  # handled by the socket-data clause (GOAWAY + broadcast_close).
  defp handle_frame({:headers, sid, end_stream?, _end_headers?, header_block}, state) do
    case H2HpackCodecPair.decode(state.codec, header_block) do
      {:ok, decoded, new_codec} ->
        state = %{state | codec: new_codec}
        # Capture the return for consistency with the other dispatch_to_caller
        # call sites. It currently returns state unchanged (so this is a no-op
        # today), but pinning the convention guards against a future version
        # that mutates state silently dropping the update only here.
        state = dispatch_to_caller(state, sid, {:headers, decoded, end_stream?})

        if end_stream? do
          release_stream_after_end(state, sid)
        else
          state
        end

      {:error, reason} ->
        Logger.warning("[H2ConnectionHolder] HPACK decode error: #{inspect(reason)}")
        state = queue_frame(state, encode_goaway(0, H2HpackCodecPair.error_code(reason)))

        state
        |> broadcast_close({:hpack_decode_error, reason})
        |> Map.put(:closing?, true)
    end
  end

  # RFC 9113 §6.9.1: DATA past a receive window is a FLOW_CONTROL_ERROR.
  # WINDOW_UPDATE is withheld until the consumer has taken the bytes (see
  # `accept_data/5`), and that bounds what a consumer has queued only when an
  # upstream that sends on regardless is stopped. A stream's own window is
  # asked about only while the stream is tracked: its bookkeeping goes with it.
  defp handle_frame({:data, sid, end_stream?, payload, flow_size}, state) do
    scope = if Map.has_key?(state.streams, sid), do: sid, else: 0

    case H2FlowControl.check_recv(state.flow, scope, flow_size) do
      :ok ->
        accept_data(state, sid, end_stream?, payload, flow_size)

      {:error, :connection_window} ->
        Logger.warning(
          "[H2ConnectionHolder] DATA on stream #{sid} overruns the connection's receive " <>
            "window — GOAWAY(FLOW_CONTROL_ERROR)"
        )

        state = queue_frame(state, encode_goaway(0, flow_control_error_code()))

        state
        |> broadcast_close({:protocol_error, :recv_window_overrun})
        |> Map.put(:closing?, true)

      {:error, :stream_window} ->
        Logger.warning(
          "[H2ConnectionHolder] DATA on stream #{sid} overruns the stream's receive " <>
            "window — RST_STREAM(FLOW_CONTROL_ERROR)"
        )

        # The frame did arrive, so the connection is debited for it, and
        # credited: no consumer will take it.
        flow = H2FlowControl.record_recv_orphan(state.flow, flow_size)
        state = maybe_send_window_update(%{state | flow: flow}, 0)

        state = queue_frame(state, encode_rst_stream(sid, flow_control_error_code()))
        state = dispatch_to_caller(state, sid, {:rst_stream, flow_control_error_code()})
        release_stream(state, sid, {:protocol_error, :recv_window_overrun})
    end
  end

  defp handle_frame({:rst_stream, sid, error_code}, state) do
    state = dispatch_to_caller(state, sid, {:rst_stream, error_code})
    release_stream(state, sid, {:peer_rst, error_code})
  end

  defp handle_frame({:settings, false, settings_kw}, state) do
    settings = Map.new(settings_kw)

    case H2FrameRouter.validate_settings(settings) do
      :ok ->
        apply_peer_settings(settings, state)

      {:error, code, reason} ->
        # RFC 9113 §6.5.2: out-of-range SETTINGS values are connection
        # errors. Applying them raw is worse than non-compliance:
        # `peer_max_frame_size` is used unclamped to size outgoing frames,
        # where 0 crashes the encoder (FunctionClauseError killing every
        # multiplexed stream, no GOAWAY) and > 2^24-1 wraps the 24-bit
        # frame length field, corrupting the wire.
        Logger.warning(
          "[H2ConnectionHolder] invalid upstream SETTINGS: #{reason}; GOAWAY(#{code})"
        )

        state = queue_frame(state, encode_goaway(0, code))

        state
        |> broadcast_close({:settings_error, reason})
        |> Map.put(:closing?, true)
    end
  end

  defp handle_frame({:settings, true, _}, state), do: state

  defp handle_frame({:window_update, sid, increment}, state) do
    # Late stream-level WINDOW_UPDATE for an already-released stream: applying it
    # would recreate a permanent orphan entry in `flow.stream_send`
    # (`release_stream/3` only purges while the stream is present), a
    # per-connection memory leak nothing reclaims. The stream is gone — ignore
    # it, mirroring the DATA-frame guard above. sid == 0 (connection level)
    # always applies.
    if sid != 0 and not is_map_key(state.streams, sid) do
      state
    else
      case H2FlowControl.apply_window_update(state.flow, sid, increment) do
        {:ok, new_flow} ->
          # Apply update first, then drain any pending buffered bytes
          # for the stream(s) that just got more window. sid == 0 means
          # connection-level — every stream may have new headroom.
          state = %{state | flow: new_flow}
          drain_pending_for_window_update(state, sid)

        {:error, :zero_increment} when sid == 0 ->
          # RFC 7540 §6.9: a zero increment on the connection window is a
          # CONNECTION error — orderly GOAWAY(PROTOCOL_ERROR) + close.
          Logger.warning(
            "[H2ConnectionHolder] zero-increment connection WINDOW_UPDATE — GOAWAY(PROTOCOL_ERROR)"
          )

          state = queue_frame(state, encode_goaway(0, protocol_error_code()))

          state
          |> broadcast_close({:protocol_error, :zero_window_increment})
          |> Map.put(:closing?, true)

        {:error, :zero_increment} ->
          # RFC 7540 §6.9: a zero increment on a stream is a STREAM error —
          # RST_STREAM(PROTOCOL_ERROR), release the slot, keep the connection.
          Logger.warning(
            "[H2ConnectionHolder] zero-increment WINDOW_UPDATE on stream #{sid} — RST_STREAM(PROTOCOL_ERROR)"
          )

          state = queue_frame(state, encode_rst_stream(sid, protocol_error_code()))
          state = dispatch_to_caller(state, sid, {:rst_stream, protocol_error_code()})
          release_stream(state, sid, {:protocol_error, :zero_window_increment})

        {:error, :overflow} when sid == 0 ->
          # RFC 7540 §6.9.1: a flow-control window that exceeds 2^31-1 is a
          # CONNECTION error of type FLOW_CONTROL_ERROR. Leaving the (now
          # invalid) window in place would let subsequent sends exceed the
          # peer's grant on every multiplexed stream — orderly GOAWAY + close.
          Logger.error(
            "[H2ConnectionHolder] connection WINDOW_UPDATE overflow — GOAWAY(FLOW_CONTROL_ERROR)"
          )

          state = queue_frame(state, encode_goaway(0, flow_control_error_code()))

          state
          |> broadcast_close({:protocol_error, :window_overflow})
          |> Map.put(:closing?, true)

        {:error, :overflow} ->
          # RFC 7540 §6.9.1: a stream window overflow is a STREAM error of type
          # FLOW_CONTROL_ERROR — RST_STREAM, release the slot, keep the
          # connection (the corrupted window value dies with the stream).
          Logger.error(
            "[H2ConnectionHolder] WINDOW_UPDATE overflow on stream #{sid} — RST_STREAM(FLOW_CONTROL_ERROR)"
          )

          state = queue_frame(state, encode_rst_stream(sid, flow_control_error_code()))
          state = dispatch_to_caller(state, sid, {:rst_stream, flow_control_error_code()})
          release_stream(state, sid, {:protocol_error, :window_overflow})
      end
    end
  end

  defp handle_frame({:goaway, last_stream_id, error_code, _debug}, state) do
    Logger.info(
      "[H2ConnectionHolder] received GOAWAY last_id=#{last_stream_id} code=#{error_code}"
    )

    :telemetry.execute(
      [:alternera, :streaming, :h2_holder, :goaway, :recv],
      %{system_time: System.system_time()},
      %{
        tenant_id: state.tenant_id,
        host: state.host,
        port: state.port,
        scheme: state.scheme,
        holder_pid: self(),
        last_stream_id: last_stream_id,
        error_code: error_code
      }
    )

    # Mark draining; reject new streams; deliver synthetic RST to streams
    # whose id > last_stream_id; broadcast goaway event to live callers.
    state = %{
      state
      | draining?: true,
        peer_last_stream_id: last_stream_id,
        # Recorded on the outbound_connections row at terminate (set-once).
        goaway_error_code:
          state.goaway_error_code ||
            ConnectionRecorder.h2_error_name(error_code)
    }

    state = publish_load(state)
    broadcast_goaway(state, last_stream_id, error_code)

    over_limit_sids =
      state.streams
      |> Map.keys()
      |> Enum.filter(&(&1 > last_stream_id))

    Enum.reduce(over_limit_sids, state, fn sid, acc ->
      acc = dispatch_to_caller(acc, sid, {:rst_stream, @h2_refused_stream})
      release_stream(acc, sid, {:goaway_refused, last_stream_id})
    end)
  end

  defp handle_frame({:ping, false, payload}, state) do
    # Echo ACK.
    queue_frame(state, encode_ping_ack(payload))
  end

  defp handle_frame({:ping, true, _}, state), do: state

  defp handle_frame({:push_promise, sid, promised_id, block}, state) do
    # PUSH refused per FR-H-022. RFC 7540 §8.2: when refusing server
    # push, send RST_STREAM(REFUSED_STREAM=0x7) for the **promised**
    # stream id (not the associated stream id). The originating
    # request (`sid`) continues normally — only the never-claimed
    # promised stream is rejected.
    #
    # CRITICAL: the promised-request header block MUST still be HPACK-decoded
    # even though we refuse the push. HPACK is a stateful, connection-wide
    # stream (RFC 7541 §4.4): every received block must be decoded in order to
    # keep our decoder's dynamic table in lockstep with the upstream encoder.
    # Skipping it (the prior `_block`-discard) desynced the shared decoder when
    # a PUSH_PROMISE block used incremental indexing — silently corrupting
    # EVERY subsequent HEADERS/trailers decode on this holder (cross-stream,
    # cross-tenant). Decode to advance the table, discard the decoded headers
    # (we're refusing), then refuse. A decode failure is a connection-level
    # error — mirror the HEADERS path (GOAWAY + broadcast_close).
    case H2HpackCodecPair.decode(state.codec, block) do
      {:ok, _decoded, new_codec} ->
        state = %{state | codec: new_codec}
        state = queue_frame(state, encode_rst_stream(promised_id, @h2_refused_stream))

        :telemetry.execute(
          [:alternera, :streaming, :h2, :push_promise, :refused],
          %{count: 1},
          %{
            tenant_id: state.tenant_id,
            host: state.host,
            port: state.port,
            scheme: state.scheme,
            holder_pid: self(),
            inbound_stream_id: sid,
            promised_stream_id: promised_id,
            error_code: @h2_refused_stream
          }
        )

        state

      {:error, reason} ->
        Logger.warning("[H2ConnectionHolder] PUSH_PROMISE HPACK decode error: #{inspect(reason)}")

        state = queue_frame(state, encode_goaway(0, H2HpackCodecPair.error_code(reason)))

        state
        |> broadcast_close({:hpack_decode_error, reason})
        |> Map.put(:closing?, true)
    end
  end

  defp handle_frame({:altsvc, _sid, _payload}, state), do: state
  defp handle_frame({:origin, _payload}, state), do: state
  defp handle_frame({:priority_update, _sid, _payload}, state), do: state

  # RFC 9113 §5.3.2 deprecates the priority SCHEME, so a well-formed PRIORITY
  # frame from the upstream carries no signal we act on. It only reaches us at
  # all because the router stopped `:skip`ping the frame (F20/F21) so its own
  # §6.3 / §5.3.1 rules are enforced — mirroring H2HolderCodec's clause.
  # Without this clause an upstream PRIORITY (legal at any time) raised a
  # FunctionClauseError inside handle_info/2 and killed this holder, taking
  # every multiplexed stream of every tenant on the connection with it.
  defp handle_frame({:priority, _sid, _stream_dep}, state), do: state

  # §6.3: a PRIORITY frame whose length is not 5 octets is a STREAM error of
  # type FRAME_SIZE_ERROR — reset that one stream, leave the connection (and
  # the other tenants' streams on it) alone.
  defp handle_frame({:priority_error, sid, :frame_size}, state) do
    reset_upstream_stream_error(
      state,
      sid,
      frame_size_error_code(),
      "a bad length",
      {:priority_frame_size, sid}
    )
  end

  # §5.3.1: a PRIORITY frame whose stream depends on itself is a STREAM error
  # of type PROTOCOL_ERROR — same per-stream treatment as the §6.3 length
  # rule above; one bad frame must not tear down the shared multi-tenant
  # connection.
  defp handle_frame({:priority_error, sid, :self_dependency}, state) do
    reset_upstream_stream_error(
      state,
      sid,
      protocol_error_code(),
      "a self-dependency",
      {:priority_self_dependency, sid}
    )
  end

  # §5.3.1 again, in a HEADERS priority field: a STREAM error of type
  # PROTOCOL_ERROR. Decode the block first so the shared HPACK decoder stays
  # in step with the upstream's encoder, then reset just this stream.
  defp handle_frame({:headers_priority_error, sid, header_block}, state) do
    case H2HpackCodecPair.decode(state.codec, header_block) do
      {:ok, _decoded, new_codec} ->
        state = %{state | codec: new_codec}

        Logger.warning(
          "[H2ConnectionHolder] upstream HEADERS with a self-dependent priority field sid=#{sid} — RST_STREAM(PROTOCOL_ERROR)"
        )

        if Map.has_key?(state.streams, sid) do
          state = queue_frame(state, encode_rst_stream(sid, protocol_error_code()))
          state = dispatch_to_caller(state, sid, {:rst_stream, protocol_error_code()})
          release_stream(state, sid, {:headers_priority_self_dependency, sid})
        else
          # Same §6.4 rule as `reset_upstream_stream_error/5`: the block is
          # decoded (the HPACK decoder must stay in step) but there is no
          # stream of ours to reset.
          state
        end

      {:error, reason} ->
        Logger.warning("[H2ConnectionHolder] HPACK decode error: #{inspect(reason)}")
        state = queue_frame(state, encode_goaway(0, H2HpackCodecPair.error_code(reason)))

        state
        |> broadcast_close({:hpack_decode_error, reason})
        |> Map.put(:closing?, true)
    end
  end

  # A shared, multi-tenant upstream connection must not die because the router
  # grew a frame shape this module has not been taught yet. Log loudly and
  # ignore: an unknown frame is recoverable, a dead holder is not.
  defp handle_frame(frame, state) do
    Logger.warning(
      "[H2ConnectionHolder] unhandled upstream frame #{inspect(elem(frame, 0))} — ignoring"
    )

    state
  end

  defp apply_peer_settings(settings, state) do
    # Apply settings to our flow-control bookkeeping and HPACK tables.
    flow = H2FlowControl.apply_settings(state.flow, settings)
    codec = H2HpackCodecPair.apply_settings(state.codec, settings)

    new_max_concurrent =
      Map.get(settings, :max_concurrent_streams, state.peer_max_concurrent_streams)

    new_max_frame =
      Map.get(settings, :max_frame_size, state.peer_max_frame_size)

    new_init_window =
      Map.get(settings, :initial_window_size, state.peer_initial_window_size)

    state =
      publish_load(%{
        state
        | flow: flow,
          codec: codec,
          peer_max_concurrent_streams: new_max_concurrent,
          peer_max_frame_size: new_max_frame,
          peer_initial_window_size: new_init_window
      })

    # ACK the SETTINGS.
    state = queue_frame(state, encode_settings_ack())

    # Broadcast settings change to all callers (per contract).
    broadcast_settings_changed(state, %{
      max_concurrent_streams: new_max_concurrent,
      initial_window_size: new_init_window,
      max_frame_size: new_max_frame
    })

    state
  end

  ## ── stream open/send helpers ───────────────────────────────────────────

  defp do_open_stream(state, caller, headers, end_stream?, stream_opts) do
    sid = state.next_upstream_id

    case H2HpackCodecPair.encode(state.codec, headers) do
      {:ok, header_block, new_codec} ->
        ref = make_ref()
        monitor_ref = Process.monitor(caller)

        stream_record = %{
          caller: caller,
          ref: ref,
          monitor_ref: monitor_ref,
          request_done?: end_stream?,
          # Backpressure: bytes the caller queued via send_data that
          # we couldn't send because flow-control windows were
          # insufficient. Drained on WINDOW_UPDATE. Held as iodata
          # (O(1) append); `pending_size` tracks the byte count so the
          # guards stay O(1). Never flattened wholesale — drains peel
          # frames off the front via take_from_iodata/2, so per-drain
          # cost is O(bytes sent), not O(backlog).
          pending: [],
          pending_size: 0,
          pending_end_stream?: false,
          # Response DATA received and accounted for but not yet handed to
          # the owner (see `deliver_data/4`): payloads newest first, and
          # their byte count.
          rx_buf: [],
          rx_size: 0,
          # Trailers handed to send_trailers while window-blocked DATA was
          # still queued in `pending` — held UN-encoded (HPACK encode order
          # must match wire order) and emitted by drain_pending/2 after the
          # DATA fully drains, so no DATA-after-END_STREAM corruption.
          pending_trailers: nil,
          paused?: false,
          # `open_stream/4`'s `:ack_sends` — report every write of this
          # stream's request DATA to the owner (see queue_data/4).
          ack_sends?: stream_opts.ack_sends?,
          # `open_stream/4`'s `:batch_events` (see flush_all_rx/1).
          batch_events?: stream_opts.batch_events?
        }

        # Allocate a stream send window so consume_send/3 can decrement it.
        flow = put_stream_send_window(new_codec_to_flow(state, new_codec), sid)

        new_state =
          publish_load(%{
            state
            | codec: new_codec,
              flow: flow,
              streams: Map.put(state.streams, sid, stream_record),
              caller_monitors: Map.put(state.caller_monitors, monitor_ref, sid),
              next_upstream_id: sid + 2,
              streams_total: state.streams_total + 1
          })

        # Header blocks larger than the peer's MAX_FRAME_SIZE are split into
        # HEADERS + CONTINUATION frames (RFC 7540 §6.10).
        frames =
          H2FrameRouter.encode_headers_with_continuation(
            sid,
            header_block,
            end_stream?,
            state.peer_max_frame_size
          )

        new_state = queue_frame(new_state, frames)

        handle = %{
          holder: self(),
          upstream_stream_id: sid,
          ref: ref,
          monitor_ref: monitor_ref,
          outbound_record_id: state.outbound_record_id,
          key_exchange: state.key_exchange
        }

        :telemetry.execute(
          [:alternera, :streaming, :h2_holder, :stream, :open],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            host: state.host,
            port: state.port,
            scheme: state.scheme,
            holder_pid: self(),
            upstream_stream_id: sid,
            caller_pid: caller,
            ref: ref
          }
        )

        {:ok, handle, new_state}
    end
  end

  # We need to establish a per-stream send window when the stream opens.
  # `H2FlowControl.consume_send/3` returns :insufficient_window when the
  # stream isn't in `stream_send` — so we pre-populate it with the peer's
  # advertised initial window size.
  defp put_stream_send_window(flow, sid) do
    %{flow | stream_send: Map.put(flow.stream_send, sid, flow.initial_window_size)}
  end

  defp new_codec_to_flow(state, _new_codec), do: state.flow

  defp do_send_data(state, sid, bytes, end_stream?) when byte_size(bytes) == 0 do
    # Zero-byte DATA — flow control doesn't apply; just send the frame.
    # If there's pending buffered bytes, append the end_stream marker
    # to those instead so framing order is preserved.
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_size: psize}} when psize > 0 ->
        state =
          update_in(state, [:streams, sid], fn s ->
            # INVARIANT: an END_STREAM once accepted cannot be revoked. The
            # flag is sticky-true — a later zero-byte DATA(end_stream: false)
            # (e.g. a misbehaving client sending empty DATA after its final
            # frame while the backlog is window-blocked) must not clear a
            # queued END_STREAM, or the final drained frame goes out without
            # it and the upstream waits forever.
            %{s | pending_end_stream?: s.pending_end_stream? or end_stream?}
          end)

        {:ok, state}

      _ ->
        {:ok, queue_frame(state, encode_data(sid, <<>>, end_stream?))}
    end
  end

  defp do_send_data(state, sid, bytes, end_stream?) do
    current_pending =
      case Map.fetch(state.streams, sid) do
        {:ok, %{pending_size: ps}} -> ps
        _ -> 0
      end

    cond do
      current_pending + byte_size(bytes) > state.max_pending_send_per_stream ->
        # Upstream stalled with the send window exhausted and the buffer is full —
        # tear the stream down rather than accumulate unbounded memory. The caller
        # gets {:error, :send_queue_overflow} (vs the usual :ok) so it can finalize;
        # on the send_data_async path the same reason rides the event channel as
        # {:h2_stream, ref, {:send_error, :send_queue_overflow}}.
        Logger.warning(
          "[H2ConnectionHolder] outbound pending_send overflow sid=#{sid} " <>
            "queued=#{current_pending + byte_size(bytes)}; aborting stream"
        )

        abort_on_send_overflow(state, sid, current_pending + byte_size(bytes), :stream)

      state.pending_send_total + byte_size(bytes) > state.max_pending_send_total ->
        # W5.4: per-holder AGGREGATE ceiling — a stalled upstream connection
        # bounds the holder as a whole, not just each stream (the per-stream
        # cap alone allows ~1.6 GiB at 100 streams). Abort the stream trying
        # to queue; streams with already-accepted backlogs are untouched.
        Logger.warning(
          "[H2ConnectionHolder] holder-aggregate pending_send overflow sid=#{sid} " <>
            "total=#{state.pending_send_total + byte_size(bytes)} " <>
            "(ceiling #{state.max_pending_send_total}); aborting stream"
        )

        abort_on_send_overflow(
          state,
          sid,
          state.pending_send_total + byte_size(bytes),
          :holder_aggregate
        )

      true ->
        do_send_data_buffered(state, sid, bytes, end_stream?)
    end
  end

  defp abort_on_send_overflow(state, sid, bytes_queued, scope) do
    :telemetry.execute(
      [:alternera, :streaming, :send_queue, :overflow],
      %{system_time: System.system_time(), bytes_queued: bytes_queued},
      %{tenant_id: state.tenant_id, upstream_stream_id: sid, direction: :outbound, scope: scope}
    )

    state = queue_frame(state, encode_rst_stream(sid, @h2_cancel))
    {:error, :send_queue_overflow, release_stream(state, sid, :send_queue_overflow)}
  end

  defp do_send_data_buffered(state, sid, bytes, end_stream?) do
    # If the stream already has pending buffered bytes, append. Don't
    # re-attempt to send — wait for WINDOW_UPDATE.
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_size: psize}} when psize > 0 ->
        # O(1) iolist append — do NOT flatten here (binary concat under
        # sustained backpressure is O(n²) in total buffered bytes).
        state =
          update_in(state, [:streams, sid], fn s ->
            %{
              s
              | pending: [s.pending, bytes],
                pending_size: s.pending_size + byte_size(bytes),
                # Sticky: once END_STREAM is queued it must never be cleared by a
                # later append (a `send_data(_, _, false)` after the END_STREAM
                # marker would otherwise drop it and the stream never closes).
                pending_end_stream?: s.pending_end_stream? or end_stream?
            }
          end)

        state = %{state | pending_send_total: state.pending_send_total + byte_size(bytes)}
        {:ok, state}

      _ ->
        # No backlog — try to send as much as possible right now,
        # buffering anything that doesn't fit.
        send_or_buffer(state, sid, bytes, end_stream?)
    end
  end

  # Try sending `bytes` on `sid`, buffering anything we can't fit in
  # the current windows. Emits :flow_paused exactly once when we
  # transition from "not paused" to "paused". When a whole frame doesn't fit
  # but the window is partially open, a PARTIAL DATA frame fills the
  # available window (RFC 7540 §6.9) instead of buffering everything —
  # otherwise the residual window sits unused, byte flow stops, and upstream
  # stops advancing its WINDOW_UPDATE crediting (the connection-send deadlock).
  defp send_or_buffer(state, sid, bytes, end_stream?) do
    size = byte_size(bytes)
    budget = min(H2FlowControl.available_send(state.flow, sid), size)
    {state, rest, sent} = send_pending_frames(state, sid, bytes, size, budget, end_stream?)
    leftover_size = size - sent

    if leftover_size == 0 do
      # Fully sent — nothing to buffer.
      {:ok, state}
    else
      # Some bytes are stuck on flow control. Buffer them and emit
      # :flow_paused if we weren't already paused.
      state = %{state | pending_send_total: state.pending_send_total + leftover_size}

      {was_paused?, state} =
        get_and_update_in(state, [:streams, sid], fn s ->
          new = %{
            s
            | pending: maybe_copy_boundary(rest),
              pending_size: leftover_size,
              # Sticky (see do_send_data_buffered): preserve a previously-queued
              # END_STREAM if one was set while pending_size was 0.
              pending_end_stream?: s.pending_end_stream? or end_stream?,
              paused?: true
          }

          {s.paused?, new}
        end)

      unless was_paused?, do: notify_flow_paused(state, sid)
      {:ok, state}
    end
  end

  # Emit up to `budget` bytes of `pending` as DATA frames cut at the peer's
  # MAX_FRAME_SIZE, consuming send window per frame. `budget` MUST be
  # <= H2FlowControl.available_send/2 (so every consume_send below succeeds)
  # and <= `psize` (the exact byte count of `pending`). Returns
  # {state, rest_pending, sent_bytes} — `rest_pending` is the untouched tail
  # iodata, never re-flattened; per-frame cost is O(bytes sent). END_STREAM
  # rides the final frame only when the backlog fully empties AND
  # `end_stream?` is set — a partial drain never carries the flag.
  defp send_pending_frames(state, sid, pending, psize, budget, end_stream?) do
    write_pending(state, sid, pending, psize, budget, end_stream?, 0)
  end

  # @max_write_bytes of frames to a write: a 64 KiB piece is four frames at
  # the default frame size, and a write each costs more than the frames do.
  # A larger budget (a backlog drained by one WINDOW_UPDATE can be megabytes)
  # is several writes, because the send timeout bounds ONE write: the
  # upstream has 30 seconds to take each 64 KiB, where one write of the whole
  # backlog would time out, and close the connection under every stream on
  # it, on an upstream that reads slower than the backlog divided by 30 s.
  defp write_pending(state, sid, pending, psize, budget, end_stream?, sent) do
    {state, rest, now_sent, frames} =
      do_send_pending_frames(
        state,
        sid,
        pending,
        psize,
        min(budget, @max_write_bytes),
        end_stream?,
        sent,
        []
      )

    written = now_sent - sent
    state = if written > 0, do: queue_data(state, sid, frames, written), else: state
    left = budget - written

    if written > 0 and left > 0,
      do: write_pending(state, sid, rest, psize, left, end_stream?, now_sent),
      else: {state, rest, now_sent}
  end

  # Request DATA, with the report its owner asked for (`:ack_sends`): kept
  # beside the frames and sent once the write that carries them has returned
  # (`write_queued/1`). An upstream that stops reading its TCP socket while
  # its H2 windows stay open makes that write block, and the owner must not
  # credit its own peer for bytes still waiting behind it.
  defp queue_data(state, sid, frames, nbytes) do
    state = queue_frame(state, frames)

    case state.streams do
      %{^sid => %{ack_sends?: true, caller: caller, ref: ref}} ->
        %{state | out_reports: add_report(state.out_reports, caller, ref, nbytes)}

      _ ->
        state
    end
  end

  defp add_report([{caller, ref, sent} | reports], caller, ref, nbytes),
    do: [{caller, ref, sent + nbytes} | reports]

  defp add_report(reports, caller, ref, nbytes), do: [{caller, ref, nbytes} | reports]

  defp do_send_pending_frames(state, _sid, pending, _psize, budget, _end_stream?, sent, frames)
       when budget <= 0 do
    {state, pending, sent, frames}
  end

  defp do_send_pending_frames(state, sid, pending, psize, budget, end_stream?, sent, frames) do
    frame_len = min(budget, state.peer_max_frame_size)
    {frame_io, rest, taken} = take_from_iodata(pending, frame_len)

    if taken == 0 do
      # pending_size disagrees with the actual iodata — never expected (the
      # pending_size bookkeeping is exact). Bail rather than loop forever.
      Logger.error(
        "[H2ConnectionHolder] pending buffer underrun on stream #{sid}: " <>
          "wanted #{frame_len} bytes, iodata exhausted (sent=#{sent}, psize=#{psize})"
      )

      {state, rest, sent, frames}
    else
      {:ok, new_flow} = H2FlowControl.consume_send(state.flow, sid, taken)
      state = %{state | flow: new_flow}
      last? = sent + taken == psize
      flags = if last? and end_stream?, do: end_stream_flag(), else: 0
      # The header as its own binary, the payload by reference: no copy.
      frame = [<<taken::24, 0x0::8, flags::8, 0::1, sid::31>> | frame_io]

      do_send_pending_frames(
        state,
        sid,
        rest,
        psize,
        budget - taken,
        end_stream?,
        sent + taken,
        [frames, frame]
      )
    end
  end

  # Take up to `n` bytes off the front of `iodata` (binaries and nested lists
  # of binaries — the only shapes `pending` ever holds) WITHOUT flattening
  # the remainder. Whole binaries are taken by reference; at most ONE binary
  # is sliced at the boundary via binary_part/3. Returns
  # {taken :: [binary()], rest :: iodata(), taken_bytes :: non_neg_integer()}.
  defp take_from_iodata(iodata, n) do
    {acc, rest, n_left} = do_take_iodata(iodata, n, [])
    {Enum.reverse(acc), rest, n - n_left}
  end

  defp do_take_iodata(rest, 0, acc), do: {acc, rest, 0}
  defp do_take_iodata(<<>>, n, acc), do: {acc, [], n}
  defp do_take_iodata([], n, acc), do: {acc, [], n}

  defp do_take_iodata(bin, n, acc) when is_binary(bin) do
    size = byte_size(bin)

    if size <= n do
      {[bin | acc], [], n - size}
    else
      # Boundary slice: the head goes out on the wire now (transient
      # sub-binary); the tail sub-binary stays in pending — see
      # maybe_copy_boundary/1 for the parent-retention policy.
      {[binary_part(bin, 0, n) | acc], binary_part(bin, n, size - n), 0}
    end
  end

  defp do_take_iodata([h | t], n, acc) do
    case do_take_iodata(h, n, acc) do
      {acc2, [], n_left} when n_left > 0 -> do_take_iodata(t, n_left, acc2)
      {acc2, [], 0} -> {acc2, t, 0}
      {acc2, rest_h, 0} -> {acc2, [rest_h | t], 0}
    end
  end

  # The retained head of a partially drained backlog may be a boundary
  # sub-binary referencing a large parent chunk. Copy SMALL remainders out
  # (:binary.copy) so a tiny tail can't pin a multi-megabyte parent alive
  # for as long as the stream sits window-blocked. Large tails keep the
  # sub-binary reference — they cover most of the parent anyway, and copying
  # them on every drain would reintroduce the O(n²) memcpy this path removed.
  defp maybe_copy_boundary(bin) when is_binary(bin) and byte_size(bin) <= @boundary_copy_max,
    do: :binary.copy(bin)

  defp maybe_copy_boundary([h | t]) when is_binary(h) and byte_size(h) <= @boundary_copy_max,
    do: [:binary.copy(h) | t]

  defp maybe_copy_boundary(rest), do: rest

  defp notify_flow_paused(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{caller: caller, ref: ref}} ->
        send(caller, {:h2_stream, ref, :flow_paused})

        :telemetry.execute(
          [:alternera, :streaming, :h2_holder, :flow, :paused],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            holder_pid: self(),
            upstream_stream_id: sid,
            caller_pid: caller,
            ref: ref
          }
        )

        :ok

      :error ->
        :ok
    end
  end

  defp notify_flow_resumed(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{caller: caller, ref: ref}} ->
        send(caller, {:h2_stream, ref, :flow_resumed})

        :telemetry.execute(
          [:alternera, :streaming, :h2_holder, :flow, :resumed],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            holder_pid: self(),
            upstream_stream_id: sid,
            caller_pid: caller,
            ref: ref
          }
        )

        :ok

      :error ->
        :ok
    end
  end

  # Called after applying a WINDOW_UPDATE — try to drain any pending
  # buffered bytes on streams that might now have window. If the
  # update was connection-level (sid 0), every stream may benefit; if
  # stream-level, only that stream.
  defp drain_pending_for_window_update(state, 0) do
    state.streams
    |> Map.keys()
    |> Enum.reduce(state, fn sid, acc -> drain_pending(acc, sid) end)
  end

  defp drain_pending_for_window_update(state, sid) do
    drain_pending(state, sid)
  end

  defp drain_pending(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_size: psize} = stream} when psize > 0 ->
        # Early-skip fully window-blocked streams BEFORE touching the
        # backlog: connection-level WINDOW_UPDATEs visit every stream with a
        # backlog, and one whose available send window is 0 can't emit a
        # single byte — any work here would be wasted.
        avail = H2FlowControl.available_send(state.flow, sid)

        if avail <= 0 do
          state
        else
          drain_pending_window(state, sid, stream, min(avail, psize))
        end

      _ ->
        state
    end
  end

  # Drain up to `budget` bytes (= min(available send window, backlog)) off
  # the front of the stream's pending iodata. Cost is O(bytes sent) per
  # drain — the unsent remainder stays as iodata and is never re-flattened
  # (a 64 KiB credit against a full 16 MiB backlog used to re-binarize the
  # whole backlog on every WINDOW_UPDATE).
  defp drain_pending_window(state, sid, stream, budget) do
    {state, rest, sent} =
      send_pending_frames(
        state,
        sid,
        stream.pending,
        stream.pending_size,
        budget,
        # END_STREAM may ride the final DATA frame ONLY when no trailers are
        # queued. With queued trailers, END_STREAM belongs on the trailing
        # HEADERS frame (send_queued_trailers/2) — setting it here too would put
        # two END_STREAM flags on the stream (RFC 7540 §5.1 → upstream
        # RST_STREAM(STREAM_CLOSED)) when DATA + trailers drain together after a
        # WINDOW_UPDATE.
        stream.pending_end_stream? and is_nil(stream.pending_trailers)
      )

    leftover_size = stream.pending_size - sent
    fully_drained? = leftover_size == 0

    state = %{state | pending_send_total: state.pending_send_total - sent}

    state =
      update_in(state, [:streams, sid], fn s ->
        %{
          s
          | pending: if(fully_drained?, do: [], else: maybe_copy_boundary(rest)),
            pending_size: leftover_size,
            # Cleared only once the END_STREAM has gone out on the final
            # frame; preserved while any bytes remain queued.
            pending_end_stream?: not fully_drained? and s.pending_end_stream?
        }
      end)

    cond do
      not fully_drained? ->
        # Still blocked — stay paused.
        state

      stream.paused? ->
        # Drained completely — flush any queued trailers, then emit resume.
        state = send_queued_trailers(state, sid)

        state =
          update_in(state, [:streams, sid], fn s ->
            %{s | paused?: false}
          end)

        notify_flow_resumed(state, sid)
        state

      true ->
        send_queued_trailers(state, sid)
    end
  end

  defp do_send_trailers(state, sid, trailers) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_size: psize}} when psize > 0 ->
        # Window-blocked DATA is still queued — emitting the trailing
        # HEADERS(+END_STREAM) now would put DATA after END_STREAM once
        # drain_pending flushes. Queue the trailers UN-encoded (HPACK
        # dynamic-table state must be mutated in wire order, so encoding
        # happens at emit time in send_queued_trailers/2) and let
        # drain_pending emit them after the DATA fully drains.
        state =
          update_in(state, [:streams, sid], fn s -> %{s | pending_trailers: trailers} end)

        {:ok, state}

      _ ->
        {:ok, encode_and_send_trailers(state, sid, trailers)}
    end
  end

  defp encode_and_send_trailers(state, sid, trailers) do
    case H2HpackCodecPair.encode(state.codec, trailers) do
      {:ok, header_block, new_codec} ->
        # Oversized trailer blocks split into HEADERS + CONTINUATION
        # (RFC 7540 §6.10) instead of failing with :header_block_too_large.
        frames =
          H2FrameRouter.encode_headers_with_continuation(
            sid,
            header_block,
            true,
            state.peer_max_frame_size
          )

        queue_frame(%{state | codec: new_codec}, frames)
    end
  end

  # Emit trailers queued behind window-blocked DATA once the DATA backlog
  # for `sid` has fully drained.
  defp send_queued_trailers(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_trailers: trailers}} when is_list(trailers) ->
        state = encode_and_send_trailers(state, sid, trailers)
        update_in(state, [:streams, sid], fn s -> %{s | pending_trailers: nil} end)

      _ ->
        state
    end
  end

  ## ── caller dispatch / lifecycle ─────────────────────────────────────────

  # §6.4 forbids RST_STREAM on a stream in the idle state, and a conformant
  # peer must treat one as a CONNECTION error — which on this shared,
  # multi-tenant holder would take down every tenant's in-flight streams over
  # one malformed PRIORITY. PRIORITY is legal on an idle stream, so a
  # malformed one can genuinely arrive for a sid we never opened (any even
  # sid; we refuse PUSH_PROMISE) or one at/above our next allocation.
  #
  # The §6.3/§5.3.1 answer is a STREAM error, and there is no stream to
  # express it on: log it and ignore the frame rather than emitting a frame
  # the RFC forbids. Streams we still hold get the mandated reset.
  defp reset_upstream_stream_error(state, sid, code, label, release_reason) do
    if Map.has_key?(state.streams, sid) do
      Logger.warning(
        "[H2ConnectionHolder] upstream PRIORITY frame with #{label} sid=#{sid} — RST_STREAM(#{code})"
      )

      state = queue_frame(state, encode_rst_stream(sid, code))
      state = dispatch_to_caller(state, sid, {:rst_stream, code})
      release_stream(state, sid, release_reason)
    else
      Logger.warning(
        "[H2ConnectionHolder] upstream PRIORITY frame with #{label} on untracked stream #{sid} — ignored (RST_STREAM would be a §6.4 violation)"
      )

      state
    end
  end

  # Any event that is not response DATA: what DATA the stream still holds
  # for its owner goes first, so the owner sees events in wire order.
  defp dispatch_to_caller(state, sid, event) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{caller: caller, ref: ref, rx_size: 0}} ->
        send(caller, {:h2_stream, ref, event})
        state

      {:ok, %{caller: caller, ref: ref}} ->
        state = flush_rx(state, sid)
        send(caller, {:h2_stream, ref, event})
        state

      :error ->
        # Stream already released; drop the event.
        state
    end
  end

  # Response DATA for the stream's owner: one `{:data, bytes, end_stream?}`
  # event for all the stream's frames in one socket read.
  #
  # A DATA frame is at most the 16 KiB we advertise, and an owner pays for
  # each event apart from its size: a message, its own bookkeeping, a write
  # to its client and an `ack_recv/2` cast back. So while the frames of one
  # read are worked through (`in_read?`), a stream's DATA is kept and handed
  # over once: when the read is done (`flush_all_rx/1`), or ahead of any
  # other event for the stream (`dispatch_to_caller/3`). Nothing
  # waits for a later read, so nothing is delayed. Flow control is unchanged:
  # the bytes were checked and recorded as unacked frame by frame before they
  # got here, and the owner acks what it writes.
  # The frame that ends the stream goes on its own, behind what was kept: an
  # owner that refuses it (an END_STREAM short of the declared length) has
  # then passed on everything before it, as it would frame by frame. An
  # empty frame is passed on as it came.
  # A stream goes into `rx_dirty` each time its kept DATA goes from empty to
  # not empty, so it is there twice when `dispatch_to_caller/3` handed its
  # DATA over and more came in the same read. `flush_all_rx/1` needs no
  # dedup: the second `take_rx/2` finds nothing kept and sends nothing.
  defp deliver_data(%{in_read?: true} = state, sid, payload, false)
       when byte_size(payload) > 0 do
    case Map.fetch(state.streams, sid) do
      {:ok, stream} ->
        dirty = if stream.rx_size == 0, do: [sid | state.rx_dirty], else: state.rx_dirty

        stream = %{
          stream
          | rx_buf: [payload | stream.rx_buf],
            rx_size: stream.rx_size + byte_size(payload)
        }

        %{state | streams: Map.put(state.streams, sid, stream), rx_dirty: dirty}

      :error ->
        # Stream already released; drop the event.
        state
    end
  end

  defp deliver_data(state, sid, payload, end_stream?),
    do: dispatch_to_caller(state, sid, {:data, payload, end_stream?})

  defp flush_rx(state, sid) do
    case take_rx(state, sid) do
      {nil, state} ->
        state

      {{caller, ref, bytes}, state} ->
        send(caller, {:h2_stream, ref, {:data, bytes, false}})
        state
    end
  end

  # The DATA a stream holds for its owner, taken out of the stream.
  defp take_rx(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{rx_size: size, rx_buf: buf, caller: caller, ref: ref} = stream} when size > 0 ->
        bytes =
          case buf do
            [one] -> one
            many -> many |> Enum.reverse() |> IO.iodata_to_binary()
          end

        state = %{
          state
          | streams: Map.put(state.streams, sid, %{stream | rx_buf: [], rx_size: 0})
        }

        {{caller, ref, bytes}, state}

      _ ->
        {nil, state}
    end
  end

  # The end of a read: every stream's kept DATA goes to its owner. An owner
  # that asked for it (`open_stream/4`'s `:batch_events`) and has DATA on
  # several streams gets them in one `{:h2_streams, events}` message, in the
  # order the streams first had DATA in the read, so it can answer the read
  # with one write to its own peer.
  defp flush_all_rx(%{rx_dirty: []} = state), do: state

  defp flush_all_rx(%{rx_dirty: [sid]} = state), do: flush_rx(%{state | rx_dirty: []}, sid)

  defp flush_all_rx(state) do
    {grouped, state} =
      state.rx_dirty
      |> Enum.reverse()
      |> Enum.reduce({[], state}, fn sid, {grouped, state} ->
        batch? = match?(%{batch_events?: true}, Map.get(state.streams, sid))

        case take_rx(state, sid) do
          {nil, state} ->
            {grouped, state}

          {{caller, ref, bytes}, state} when batch? ->
            {[{caller, {ref, {:data, bytes, false}}} | grouped], state}

          {{caller, ref, bytes}, state} ->
            send(caller, {:h2_stream, ref, {:data, bytes, false}})
            {grouped, state}
        end
      end)

    grouped
    |> Enum.reverse()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.each(fn
      {caller, [{ref, event}]} -> send(caller, {:h2_stream, ref, event})
      {caller, events} -> send(caller, {:h2_streams, events})
    end)

    %{state | rx_dirty: []}
  end

  # Mark the request half of `sid` as ended once we have sent (or queued, on a
  # window-blocked stream) its terminal END_STREAM / trailers. `release_stream_
  # after_end/2` uses this to decide whether the upstream still holds the stream
  # open when the response completes.
  defp maybe_mark_request_done(state, _sid, false), do: state

  defp maybe_mark_request_done(state, sid, true) do
    if is_map_key(state.streams, sid),
      do: update_in(state, [:streams, sid], &%{&1 | request_done?: true}),
      else: state
  end

  defp release_stream_after_end(state, sid) do
    # END_STREAM observed from upstream — the receive (response) half is
    # complete. If we have NOT yet ended the request half (e.g. an early 4xx
    # response before the client's upload finished), the upstream still counts
    # this stream against its SETTINGS_MAX_CONCURRENT_STREAMS limit (RFC 9113
    # §5.1.2: half-closed(remote) still counts) until it is closed. Send
    # RST_STREAM(NO_ERROR) so the upstream frees the slot in lockstep with us —
    # otherwise the holder's open_streams says free while the upstream keeps it,
    # drifting capacity and triggering REFUSED_STREAM bursts.
    state =
      case Map.fetch(state.streams, sid) do
        {:ok, %{request_done?: false}} ->
          queue_frame(state, encode_rst_stream(sid, @h2_no_error))

        {:ok, %{pending_end_stream?: true}} ->
          # `request_done?` is set when END_STREAM is QUEUED (window-blocked
          # stream), but here it's still buffered behind flow control and never
          # reached the upstream — which therefore still holds the stream open.
          # `release_stream/3` below drops the buffered END_STREAM, so RST the
          # stream to free the upstream slot in lockstep (else its open-stream
          # count drifts and triggers REFUSED_STREAM bursts, exactly what the
          # request_done?: false branch above guards against).
          queue_frame(state, encode_rst_stream(sid, @h2_no_error))

        _ ->
          state
      end

    release_stream(state, sid, :end_stream)
  end

  defp release_stream(state, sid, reason) do
    # DATA the stream still holds for its owner was received before whatever
    # ends the stream here, so the owner gets it first.
    state = flush_rx(state, sid)

    case Map.pop(state.streams, sid) do
      {nil, _} ->
        state

      {%{monitor_ref: mref, caller: caller, ref: ref, pending_size: pending_size}, streams} ->
        Process.demonitor(mref, [:flush])
        state = remember_locally_closed(state, sid, reason)

        # W5.4: the released stream's window-blocked backlog leaves the
        # holder-aggregate pending accounting with it.
        state = %{state | pending_send_total: state.pending_send_total - pending_size}

        # Credit the connection-level accounting for any dispatched-but-
        # unacked bytes BEFORE dropping the stream's flow bookkeeping: no
        # consumer will ack them now (the stream-level window dies with the
        # stream), and without the credit the shared connection window leaks
        # on every stream torn down mid-flight, starving every other stream
        # on this holder. Late acks for this sid become no-ops.
        flow = H2FlowControl.credit_unacked_on_release(state.flow, sid)

        # Remove flow-control bookkeeping for this stream.
        flow = %{
          flow
          | stream_send: Map.delete(flow.stream_send, sid),
            stream_recv: Map.delete(flow.stream_recv, sid),
            stream_drained: Map.delete(flow.stream_drained, sid)
        }

        :telemetry.execute(
          [:alternera, :streaming, :h2_holder, :stream, :close],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            host: state.host,
            port: state.port,
            scheme: state.scheme,
            holder_pid: self(),
            upstream_stream_id: sid,
            caller_pid: caller,
            ref: ref,
            reason: reason
          }
        )

        new_state =
          publish_load(%{
            state
            | streams: streams,
              caller_monitors: Map.delete(state.caller_monitors, mref),
              flow: flow
          })

        # The release credit may have pushed the connection's drained count
        # past the WINDOW_UPDATE threshold — flush it now so the upstream
        # isn't left waiting on acks that will never arrive.
        new_state = maybe_send_window_update(new_state, 0)

        cond do
          map_size(new_state.streams) > 0 ->
            new_state

          new_state.close_when_idle? ->
            # Retired holder: its last stream just ended, close now.
            send(self(), :idle_close)
            new_state

          true ->
            arm_idle_timer(new_state)
        end
    end
  end

  # Notify every live stream caller that the connection is gone. Idempotent:
  # the first call wins (flagged via :close_broadcast?) so close paths that
  # broadcast before stopping don't double-notify from terminate/2.
  defp broadcast_close(state, reason) do
    if Map.get(state, :close_broadcast?, false) do
      state
    else
      state = flush_all_rx(state)

      Enum.each(state.streams, fn {_sid, %{caller: caller}} ->
        send(caller, {:h2_holder, self(), {:closed, reason}})
      end)

      Map.put(state, :close_broadcast?, true)
    end
  end

  defp broadcast_goaway(state, last_id, code) do
    Enum.each(state.streams, fn {_sid, %{caller: caller}} ->
      send(caller, {:h2_holder, self(), {:goaway, last_id, code}})
    end)
  end

  defp broadcast_settings_changed(state, settings_diff) do
    Enum.each(state.streams, fn {_sid, %{caller: caller}} ->
      send(caller, {:h2_holder, self(), {:settings_changed, settings_diff}})
    end)
  end

  ## ── window updates ──────────────────────────────────────────────────────

  defp maybe_send_window_update(state, sid) do
    case H2FlowControl.window_update_to_send(state.flow, sid) do
      {:ok, increment} ->
        state = queue_frame(state, encode_window_update(sid, increment))

        # The peer may send that much more; the drained count starts again.
        %{state | flow: H2FlowControl.window_update_sent(state.flow, sid, increment)}

      :no_update_needed ->
        state
    end
  end

  ## ── frame encoders ──────────────────────────────────────────────────────

  # HEADERS frames (request open + trailers) are encoded via
  # H2FrameRouter.encode_headers_with_continuation/4 — see do_open_stream
  # and encode_and_send_trailers.

  defp encode_data(sid, payload, end_stream?) do
    flags = if end_stream?, do: end_stream_flag(), else: 0
    encode_frame(0x0, flags, sid, payload)
  end

  defp encode_rst_stream(sid, error_code) do
    encode_frame(0x3, 0, sid, <<error_code::32>>)
  end

  defp encode_settings_ack do
    encode_frame(0x4, 0x1, 0, <<>>)
  end

  defp encode_window_update(sid, increment) do
    encode_frame(0x8, 0, sid, <<0::1, increment::31>>)
  end

  defp encode_ping_ack(payload) do
    encode_frame(0x6, 0x1, 0, payload)
  end

  defp encode_goaway(last_id, error_code) do
    encode_frame(0x7, 0, 0, <<0::1, last_id::31, error_code::32>>)
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp end_stream_flag, do: 0x1

  defp protocol_error_code, do: 0x1

  defp flow_control_error_code, do: 0x3

  # RFC 9113 §6.3: PRIORITY with a length other than 5 octets.
  defp frame_size_error_code, do: 0x6

  ## ── socket helpers ──────────────────────────────────────────────────────

  defp socket_transport(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket, do: :tls
  defp socket_transport(_), do: :tcp

  # `active: true`, not `:once` (D-14, spec 047): the holder must go on
  # reading while it is blocked in a send. An upstream like Bandit writes
  # from the process that reads its connection, and reads nothing until the
  # write is done; under `:once` the holder re-armed only between messages,
  # so a holder blocked sending an upload left the upstream blocked sending a
  # download, both TCP buffers filled, and neither side read until the 30 s
  # send timeout (`H2Connector`) took the connection and every stream on it.
  # With `active: true` the socket keeps delivering into the mailbox while
  # the send waits. What can pile up there is bounded by the receive windows
  # this holder grants (at most 4 MiB a stream, 16 MiB the connection): the credit is
  # the backpressure, not the socket (see the RECEIVE-SIDE BACKPRESSURE
  # INVARIANT above), and DATA past a window is refused when it is handled.
  # Frames that are not DATA and carry no progress (PING, SETTINGS, PRIORITY,
  # PUSH_PROMISE, a repeated GOAWAY, empty frames) are bounded by the
  # control-frame allowance instead (`counts_frame/2`). Both are enforced
  # when a frame is handled, and WINDOW_UPDATE by neither, so the socket data
  # waiting in the mailbox is itself held to twice the connection window
  # (`check_mailbox/1`).
  defp set_active(socket, :tls), do: :ssl.setopts(socket, active: true)
  defp set_active(socket, :tcp), do: :inet.setopts(socket, active: true)

  # What the holder writes is queued and goes out in as few socket writes as
  # the traffic allows. A TLS write is a call to the connection's sender
  # process, and the holder waits for its answer: with a write per frame a
  # busy holder spent over 40% of its time in that wait, with messages
  # queued behind it and the machine idle, and one connection carried little
  # more than half of what it can.
  #
  # The queue is written when the mailbox is empty (`write_when_idle/1`), so
  # a frame never waits for traffic that may not come, and a lone request is
  # written at once. Under a steady load it is written at @max_queued_frames
  # frames, @max_queued_messages messages or @max_write_bytes, whichever comes
  # first: the send timeout bounds one write (see `write_pending/7`).
  #
  # The order on the wire is the order of the calls, which HPACK depends on.
  # A caller that drops the state this returns drops its frame.
  defp queue_frame(state, frame) do
    bytes = IO.iodata_length(frame)

    state =
      if state.out_bytes + bytes > @max_write_bytes, do: write_queued(state), else: state

    %{
      state
      | out: [state.out, frame],
        out_frames: state.out_frames + 1,
        out_bytes: state.out_bytes + bytes
    }
  end

  # What every callback returns through. With nothing waiting the queue is
  # written here, ahead of a call's reply: waking the caller first would add
  # that to the time of a request on its own. Otherwise the zero timeout
  # stands in for the check: it comes back as `:timeout` once the mailbox is
  # empty, also when what was waiting is a system message, which no callback
  # of ours sees.
  defp write_when_idle({:reply, reply, state}) do
    case write_if_due(state) do
      %{out_frames: 0} = state -> {:reply, reply, state}
      state -> {:reply, reply, state, 0}
    end
  end

  defp write_when_idle({:noreply, state}) do
    case write_if_due(state) do
      %{out_frames: 0} = state -> {:noreply, state}
      state -> {:noreply, state, 0}
    end
  end

  # `terminate/2` writes what is queued.
  defp write_when_idle({:stop, _reason, _state} = stop), do: stop

  defp write_if_due(%{out_frames: 0} = state), do: state

  defp write_if_due(%{out_frames: frames, out_bytes: bytes, out_messages: messages} = state)
       when frames >= @max_queued_frames or bytes >= @max_write_bytes or
              messages + 1 >= @max_queued_messages,
       do: write_queued(state)

  defp write_if_due(state) do
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, 0} -> write_queued(state)
      _waiting -> %{state | out_messages: state.out_messages + 1}
    end
  end

  defp write_queued(%{out_frames: 0} = state), do: state

  defp write_queued(state) do
    send_frames(state, state.out)

    # Also after a failed write, which `send_frames/2` logs: the reports only let
    # an upload go on, and the socket's close event that follows ends every
    # stream they are for.
    state.out_reports
    |> Enum.reverse()
    |> Enum.each(fn {caller, ref, nbytes} ->
      send(caller, {:h2_stream, ref, {:data_sent, nbytes}})
    end)

    drop_queued(state)
  end

  # The socket is gone: there is nobody to write to. The `:data_sent` reports
  # owed go too, since the bytes were not sent; their owners are told that the
  # connection closed.
  defp drop_queued(state),
    do: %{state | out: [], out_frames: 0, out_bytes: 0, out_messages: 0, out_reports: []}

  # W8.3: a failed upstream send (GOAWAY/RST/WINDOW_UPDATE/DATA on a dying
  # socket) is logged here at the choke point. The socket-close event that
  # follows drives the actual teardown; this is observability, not control
  # flow.
  defp send_frames(state, frames) do
    case do_send_frame(state, frames) do
      :ok ->
        :ok

      {:error, :timeout} ->
        # The upstream read nothing for the whole send timeout and the socket
        # is closed under every stream on it (`send_timeout_close`); the
        # `:closed` failures that follow are its echo.
        Logger.error(
          "[H2ConnectionHolder] upstream send timed out " <>
            "(#{state.upstream_transport} #{inspect(state.host)}:#{inspect(state.port)}): " <>
            "the upstream stopped reading; the connection is closed with " <>
            "#{map_size(state.streams)} stream(s) on it"
        )

      {:error, reason} ->
        Logger.warning(
          "[H2ConnectionHolder] upstream send failed " <>
            "(#{state.upstream_transport} #{inspect(state.host)}:#{inspect(state.port)}): " <>
            inspect(reason)
        )
    end

    :ok
  end

  defp do_send_frame(%{upstream_socket: socket, upstream_transport: :tls}, frame) do
    :ssl.send(socket, frame)
  end

  defp do_send_frame(%{upstream_socket: socket, upstream_transport: :tcp}, frame) do
    :gen_tcp.send(socket, frame)
  end

  defp close_socket(%{upstream_socket: nil}), do: :ok
  defp close_socket(%{upstream_socket: socket, upstream_transport: :tls}), do: :ssl.close(socket)

  defp close_socket(%{upstream_socket: socket, upstream_transport: :tcp}),
    do: :gen_tcp.close(socket)

  ## ── idle timer ──────────────────────────────────────────────────────────

  defp arm_idle_timer(state) do
    if state.idle_timer_ref, do: Process.cancel_timer(state.idle_timer_ref)
    ref = Process.send_after(self(), :idle_close, state.idle_close_ms)
    refresh_byte_snapshot(%{state | idle_timer_ref: ref})
  end

  # Re-arm happens on activity, so the snapshot stays close to the final
  # counters even when the upstream later closes the socket out from under
  # us (getstat on a dead socket fails, keeping the previous snapshot).
  defp refresh_byte_snapshot(state) do
    case ConnectionRecorder.socket_byte_stats(
           state.upstream_socket,
           state.upstream_transport
         ) do
      stats when map_size(stats) > 0 -> %{state | byte_stats_snapshot: stats}
      _ -> state
    end
  end

  defp cancel_idle_timer(state) do
    if state.idle_timer_ref, do: Process.cancel_timer(state.idle_timer_ref)
    %{state | idle_timer_ref: nil}
  end

  ## ── settings helper ────────────────────────────────────────────────────

  defp peer_setting(settings, key) when is_list(settings), do: Keyword.get(settings, key)
  defp peer_setting(settings, key) when is_map(settings), do: Map.get(settings, key)
  defp peer_setting(_, _), do: nil
end
