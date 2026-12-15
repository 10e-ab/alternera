defmodule Alternera.Proxy.Streaming.H1ConnectionPool do
  @moduledoc """
  Pool-of-pools facade for `H1Connection`. Closes FR-017a from feature 023.

  Cut #2 (this version) uses `NimblePool`. The `transaction/3` fn
  receives an **`H1Connection` struct** (not a worker pid), and runs
  inside the caller process — every operation on the conn is a normal
  function call doing direct socket I/O. No GenServer.call hops on the
  hot path.

  Contract: `specs/023-streaming-proxy/contracts/h1-connection-pool.md`.

  ## Race semantics

  Pools register via `{:via, Registry, {H1PoolRegistry, key}}` as their
  NimblePool `:name`. When two callers race to spawn a pool for the
  same key, the loser sees `{:error, {:already_started, pid}}` from
  `DynamicSupervisor.start_child/2` and returns the winner's pid — no
  separate coordinator GenServer needed.

  ## Generations

  The last key element is the tenant's pool generation
  (`PoolManager.generation/1`). A settings save bumps it, so the next
  `acquire/5` misses the registry and spawns a pool under the new settings
  while the previous generation's pools drain (`PoolManager`).

  ## Pools per tenant

  A pool is spawned per key before anything is dialed: the SSRF guard and
  the self-loop guard run at the dial, inside the caller's transaction,
  where the refusal is answered and recorded. A client that walks hosts or
  ports would therefore leave a process, and whatever connections it
  opened, behind per target until `H1PoolSweeper` passes. `acquire/5`
  bounds that: a tenant holds at most `max_pools_per_tenant/0` pools, and a
  spawn at the bound first terminates the tenant's idle pool that was used
  longest ago. A pool with a caller in flight is never terminated, so the
  bound is exceeded only by as many pools as the tenant has requests in
  flight, which its connection quota bounds. Nothing is refused: what a
  tenant past the bound loses is the reuse of its coldest connection. The
  count and the spawn are not atomic, so concurrent spawns can pass the
  bound by the number of callers racing.

  ## Connection-bound authentication

  Nothing in the key names the inbound client, so a pooled connection serves
  whichever client checks it out next. Some origins authenticate the
  connection rather than the request: NTLM always, Negotiate (Kerberos) when
  the server keeps the authentication (`Persistent-Auth: true`). A
  connection such an exchange signed in is retired, never pooled
  (`retire_if_connection_bound/4`), or the next client's request on it would
  run as the user who signed in. A challenge leg (a 401) is not signed in
  and stays pooled. The cost is a new connection per authenticated
  exchange; pinning such a connection to its inbound connection is not
  done.
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.Proxy.PoolManager
  alias Alternera.Settings.Defaults

  alias Alternera.Proxy.Streaming.{
    H1Connection,
    H1NimbleWorker,
    H1PoolRegistry,
    H1PoolSupervisor,
    H1PoolSweeper,
    SiteDial
  }

  @default_checkout_timeout_ms 5_000
  @max_pools_per_tenant 1_000

  @doc "Workers per pool key when the tenant sets no `streaming_h1_pool_size`."
  @spec default_size() :: pos_integer()
  def default_size, do: Defaults.streaming_h1_pool_size()

  @doc """
  Pools one tenant may hold before a spawn evicts its least recently used
  idle pool (see "Pools per tenant" in the module documentation).
  """
  @spec max_pools_per_tenant() :: pos_integer()
  def max_pools_per_tenant, do: @max_pools_per_tenant

  @type dial_class ::
          boolean() | :reserved | {:site, site_id :: binary(), size :: pos_integer()}

  @type key ::
          {tenant_id :: binary() | nil, host :: binary(), port :: pos_integer(),
           scheme :: :http | :https, dial_class(), client_identity_fp :: binary() | nil,
           generation :: non_neg_integer()}

  @type fun_result ::
          {:ok, term(), H1Connection.t()}
          | {:close, term()}
          | {:close, term(), H1Connection.t()}
          | {:retry, term()}
          | {:retry, term(), H1Connection.t()}
          | {:error, term()}
          | {:error, term(), H1Connection.t()}

  ## ── public API ─────────────────────────────────────────────────────────

  @doc """
  `conn` marked to be retired rather than pooled when its exchange may have
  authenticated the connection itself (see "Connection-bound
  authentication"): the request carried `Authorization: NTLM …` or
  `Negotiate …` and was not answered 401, or the response says
  `Persistent-Auth: true`. `request_headers` and `response_headers` are
  lower-cased names, as parsed.
  """
  @spec retire_if_connection_bound(H1Connection.t(), list(), integer(), list()) ::
          H1Connection.t()
  def retire_if_connection_bound(
        %H1Connection{} = conn,
        request_headers,
        status,
        response_headers
      ) do
    if connection_bound?(request_headers, status, response_headers) do
      Logger.debug(
        "[H1ConnectionPool] #{conn.host}:#{conn.port} answered a connection-bound " <>
          "authentication (NTLM/Negotiate) — retiring the connection instead of pooling it"
      )

      %{conn | discard?: true}
    else
      conn
    end
  end

  @doc false
  @spec connection_bound?(list(), integer(), list()) :: boolean()
  def connection_bound?(request_headers, status, response_headers) do
    (status != 401 and Enum.any?(request_headers, &connection_auth_header?/1)) or
      Enum.any?(response_headers, &persistent_auth?/1)
  end

  defp connection_auth_header?({"authorization", value}) when is_binary(value),
    do: connection_scheme?(value)

  defp connection_auth_header?(_header), do: false

  defp connection_scheme?(value) do
    case value |> String.trim_leading() |> :binary.split(" ") do
      [scheme | _] -> HeaderUtils.lower_in?(scheme, ["ntlm", "negotiate"])
      _ -> false
    end
  end

  defp persistent_auth?({"persistent-auth", value}) when is_binary(value),
    do: HeaderUtils.lower?(String.trim(value), "true")

  defp persistent_auth?(_header), do: false

  @spec acquire(binary() | nil, binary(), pos_integer(), :http | :https, keyword()) ::
          {:ok, pid()} | {:error, term()}
  def acquire(tenant_id, host, port, scheme, opts \\ [])
      when scheme in [:http, :https] and is_integer(port) do
    # The dial class is part of the key so reverse-proxy connections (which
    # dial their site's fixed upstream under the guard's reverse check, where
    # an allowlisted host is still looked up) get their OWN pools — a forward
    # request never reuses a connection that was dialed under another check.
    reverse_trusted? = Keyword.get(opts, :reverse_trusted?, false)

    # A reverse site's own upstream gets a pool of its own, sized by the site
    # (`ReverseSite.upstream_pool_size`): one origin carries all of a site's
    # traffic, so it needs a larger pool than a forward host does, and two
    # sites on the same origin do not take each other's connections. The size
    # is in the key, so saving a new one moves the site to a new pool and
    # leaves the old one to the sweeper, as a new client identity does.
    dial_class =
      case SiteDial.site_id(opts) do
        site_id when is_binary(site_id) ->
          {:site, site_id, Keyword.get(opts, :size, default_size())}

        nil ->
          reverse_trusted?
      end

    # `client_identity_fp` (feature 028, FR-010): the SHA-256 fingerprint of
    # the upstream client certificate this request selected, or nil. In the
    # key so connections dialed under different mTLS identities are never
    # interchanged — and so activating/rotating/deleting a certificate
    # changes the key, stranding old pools for the sweeper instead of
    # needing any invalidation plumbing (FR-009).
    client_identity_fp = Keyword.get(opts, :client_identity_fp)

    key =
      {tenant_id, host, port, scheme, dial_class, client_identity_fp,
       PoolManager.generation(tenant_id)}

    # The registry drops a dead pool's entry asynchronously (its monitor
    # fires after the exit), so a lookup right after `stop_tenant/1` — the
    # `:noproc` re-acquire in `transaction/4` is exactly that moment — can
    # still hand back the dead pid. Treat it as a miss; `spawn_pool/5`
    # resolves the race with the registry via `:already_started`.
    case Registry.lookup(H1PoolRegistry, key) do
      [{pid, _}] ->
        if Process.alive?(pid), do: {:ok, pid}, else: spawn_pool(key, host, port, scheme, opts)

      [] ->
        spawn_pool(key, host, port, scheme, opts)
    end
  end

  @doc """
  Enumerate every H1 pool currently registered. Returns one map per
  pool — used by the UI/API observability surfaces to render the
  streaming substrate's pool inventory.
  """
  @spec list_pools() :: [
          %{
            tenant_id: binary() | nil,
            host: binary(),
            port: pos_integer(),
            scheme: :http | :https,
            client_identity_fp: binary() | nil,
            pid: pid()
          }
        ]
  def list_pools do
    Registry.select(H1PoolRegistry, [
      {{{:"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :_}, :"$7", :_}, [],
       [
         %{
           tenant_id: :"$1",
           host: :"$2",
           port: :"$3",
           scheme: :"$4",
           client_identity_fp: :"$6",
           pid: :"$7"
         }
       ]}
    ])
  end

  @doc """
  Forcibly terminate every H1 pool for `tenant_id`, whatever its
  generation. Behind the tenant page's "Force Apply Pools" and the protocol
  settings save — requests in flight on the pools fail. Returns the count
  of pools terminated.
  """
  @spec stop_tenant(binary() | nil) :: non_neg_integer()
  def stop_tenant(tenant_id) do
    pids =
      Registry.select(H1PoolRegistry, [
        {{{:"$1", :_, :_, :_, :_, :_, :_}, :"$2", :_}, [{:==, :"$1", tenant_id}], [:"$2"]}
      ])

    Enum.each(pids, &terminate_pool/1)

    length(pids)
  end

  @doc "The tenant ids with a pool on this node, without repeats (no `nil`)."
  @spec pooled_tenant_ids() :: [String.t()]
  def pooled_tenant_ids do
    H1PoolRegistry
    |> Registry.select([
      {{{:"$1", :_, :_, :_, :_, :_, :_}, :_, :_}, [{:is_binary, :"$1"}], [:"$1"]}
    ])
    |> Enum.uniq()
  end

  @doc """
  Pids of the tenant's pools registered under a generation older than
  `generation` — the pools a recreation drains (`PoolManager`).
  """
  @spec stale_pool_pids(binary() | nil, non_neg_integer()) :: [pid()]
  def stale_pool_pids(tenant_id, generation) do
    Registry.select(H1PoolRegistry, [
      {{{:"$1", :_, :_, :_, :_, :_, :"$2"}, :"$3", :_},
       [{:andalso, {:==, :"$1", tenant_id}, {:<, :"$2", generation}}], [:"$3"]}
    ])
  end

  @doc """
  Terminate one pool. `:ok` when it was terminated, `{:error, :not_found}`
  when the pid is not a pool of `H1PoolSupervisor` (already gone, or a
  holder's pid handed over by a mixed drain list).
  """
  @spec terminate_pool(pid()) :: :ok | {:error, :not_found}
  def terminate_pool(pid) do
    DynamicSupervisor.terminate_child(H1PoolSupervisor, pid)
  end

  @doc """
  Run `fun` with a checked-out `H1Connection` struct. The fun MUST
  return one of:

    * `{:ok, result, conn}` — keep the (updated) conn in the pool;
      the pool wraps the result as `{:ok, result}`.
    * `{:close, result, conn}` — drop the conn from the pool (drain failed,
      close-delimited body, a `Connection: close` response, etc.); the pool
      wraps as `{:ok, result}`. The conn is closed here, in the caller, and
      its `outbound_connections` row closed with this checkout's counts.
      Prefer it wherever the fun still holds the conn: a worker checked out
      unconnected is dialed by the caller, so the pool's copy of it has no
      socket and no row id, and only the caller's conn can close the row.
    * `{:close, result}` — the same, for a fun that no longer holds the
      conn; the pool closes its own copy of the worker.
    * `{:retry, reason}` — drop the conn AND re-run the fun once with
      a fresh worker. Used for stale-connection errors detected before
      any inbound bytes were consumed (mirrors legacy
      `ByteFaithfulForward`'s `:retry_with_fresh_upstream`).
    * `{:error, reason}` — drop the conn; the pool returns `{:error, reason}`.
    * `{:retry, reason, conn}` / `{:error, reason, conn}` — the same, and the
      conn is closed here like a `{:close, result, conn}`'s. A dial that
      succeeded before the failure opened a row only that conn can close.

  On checkout timeout: `{:error, :pool_full}`. When the pool is gone —
  stopped before the call, or torn down while the checkout was queued (e.g.
  `stop_tenant/1` on a settings save) — `{:error, :noproc}`.

  `:noproc` is ALWAYS a pre-`fun` failure: `NimblePool.checkout!/4` only
  exits on a dead pool before it hands over a worker, and it demonitors the
  pool before invoking `fun` (check-in is a plain `send`). So nothing has
  been sent upstream and the caller may re-`acquire/5` and retry for any
  method, idempotent or not. An `exit` raised inside `fun` itself surfaces
  as `{:error, reason}` with the raw exit reason and is never confused with
  either pool condition. A pool lost on the checkout that follows a
  `{:retry, _}` — i.e. AFTER `fun` already ran once — is reported as
  `{:error, {:retry_exhausted, {:pool_gone, reason}}}`, never as `:noproc`.

  ## Options

    * `:reacquire` — a zero-arity fun returning `{:ok, pool_pid} | {:error, _}`.
      When given, a `:noproc` on the first checkout is handled here: the fun
      is called once (it should re-run the caller's `acquire/5` with FRESH
      options — a settings save is what usually stops a pool, and it may have
      changed the pool size or identity) and the transaction runs on the pool
      it returns, exactly once. Without it `{:error, :noproc}` is returned.
    * `:checkout_meta` — telemetry metadata (`tenant_id` at least). When
      given, the transaction's checkout emits
      `[:alternera, :pool, :checkout]` with `%{duration: µs}`: the time
      the caller waited in the pool's queue for a worker, which is what a pool
      too small for its load shows as. One sample per transaction: the
      checkout a `{:retry, _}` makes after it is not sampled, or every stale
      keep-alive connection would add a near-zero wait. A checkout that times
      out emits `[:alternera, :streaming, :h1_pool, :checkout_full]`
      instead, the retry's included, so every caller of the pool counts the
      requests a full pool turned away.
    * `:deadline` — monotonic ms by which each checkout must end, a Request
      step's call's (`H1PoolForwarder`). Every checkout, the one after a
      `{:retry, _}` included, waits the least of `checkout_timeout_ms` and the
      time left to it, and one the deadline shortened emits no
      `checkout_full` when it times out: the deadline ended it, not the pool.
  """
  @spec transaction(pid(), (H1Connection.t() -> fun_result()), pos_integer(), keyword()) ::
          {:ok, term()} | {:error, :pool_full | :noproc | term()}
  def transaction(pool_pid, fun, checkout_timeout_ms \\ @default_checkout_timeout_ms, opts \\ [])
      when is_function(fun, 1) do
    meta = Keyword.get(opts, :checkout_meta)
    wait = {checkout_timeout_ms, Keyword.get(opts, :deadline)}

    case do_transaction(pool_pid, fun, wait, _retries_left = 1, meta) do
      {:error, :noproc} = error ->
        case Keyword.get(opts, :reacquire) do
          nil ->
            error

          reacquire when is_function(reacquire, 0) ->
            reacquire_and_run(reacquire, fun, wait, meta)
        end

      other ->
        other
    end
  end

  defp reacquire_and_run(reacquire, fun, wait, meta) do
    case reacquire.() do
      {:ok, fresh_pool} ->
        Logger.warning(
          "[H1ConnectionPool] pool gone before checkout; re-acquired #{inspect(fresh_pool)} " <>
            "and running the exchange once"
        )

        do_transaction(fresh_pool, fun, wait, _retries_left = 1, meta)

      {:error, _} = error ->
        error
    end
  end

  # The wait for this checkout, recomputed per checkout so a retry's gets
  # only what is left of a deadline, and whether the deadline shortened it.
  defp checkout_wait({timeout, nil}), do: {timeout, false}

  defp checkout_wait({timeout, deadline}) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)
    if left < timeout, do: {left, true}, else: {timeout, false}
  end

  defp do_transaction(pool_pid, fun, wait, retries_left, meta) do
    {checkout_timeout_ms, deadline_cut?} = checkout_wait(wait)
    H1PoolSweeper.mark_activity(pool_pid)
    H1PoolSweeper.mark_busy(pool_pid)
    queued_at = System.monotonic_time(:microsecond)

    try do
      result =
        NimblePool.checkout!(
          pool_pid,
          :checkout,
          fn _from, %H1Connection{} = conn ->
            emit_checkout_wait(meta, System.monotonic_time(:microsecond) - queued_at)
            run_checked_out(fun, conn, pool_pid)
          end,
          checkout_timeout_ms
        )

      H1PoolSweeper.mark_activity(pool_pid)

      case result do
        {:retry, reason} when retries_left > 0 ->
          # Worker we just used was already removed (we returned :close
          # to NimblePool). A fresh checkout will spawn or pick a
          # different (warm or fresh-connect) worker. The recursive
          # call's mark_busy/idle balances on its own; the OUTER after
          # block still decrements once, balancing this scope's
          # mark_busy from above.
          case do_transaction(
                 pool_pid,
                 fun,
                 wait,
                 retries_left - 1,
                 retry_meta(meta)
               ) do
            # `fun` already ran once (the request may have reached the
            # upstream), so a pool lost on the retry checkout must NOT
            # surface as `:noproc` — that shape promises nothing was sent.
            {:error, :noproc} -> {:error, {:retry_exhausted, {:pool_gone, reason}}}
            other -> other
          end

        {:retry, reason} ->
          {:error, {:retry_exhausted, reason}}

        other ->
          other
      end
    catch
      # Every exit reaching here comes from `NimblePool.checkout!/4` itself
      # (exits inside `fun` are converted above), i.e. from BEFORE `fun` ran:
      # `:timeout` = queued past the deadline; anything else (`:noproc`,
      # `:shutdown`, `:killed`, a crash reason from the pool's `:DOWN`) = the
      # pool is gone. Collapse the latter to `:noproc` so callers have ONE
      # shape that means "nothing was sent — re-acquire and retry".
      :exit, {:timeout, {NimblePool, :checkout, _}} ->
        # A wait a deadline shortened ended on that deadline, not on a full
        # pool. `NimblePool.checkout!/4` with 0 left times out at once.
        unless deadline_cut?, do: emit_checkout_full(meta)
        {:error, :pool_full}

      :exit, {pool_gone, {NimblePool, :checkout, _}} ->
        # The reason is the only record of WHY the pool went away (a
        # `:shutdown` from stop_tenant/1 is routine; a crash reason is not).
        Logger.warning(
          "[H1ConnectionPool] pool #{inspect(pool_pid)} gone before checkout: #{inspect(pool_gone)}"
        )

        {:error, :noproc}

      :exit, reason ->
        {:error, reason}
    after
      H1PoolSweeper.mark_idle(pool_pid)
    end
  end

  # The checkout after a `{:retry, _}`: its timeout still counts, its wait
  # is not a sample of its own.
  defp retry_meta(nil), do: nil
  defp retry_meta(meta), do: Map.put(meta, :retry?, true)

  defp emit_checkout_wait(nil, _duration_us), do: :ok
  defp emit_checkout_wait(%{retry?: true}, _duration_us), do: :ok

  defp emit_checkout_wait(meta, duration_us) do
    :telemetry.execute([:alternera, :pool, :checkout], %{duration: duration_us}, meta)
  end

  defp emit_checkout_full(nil), do: :ok

  defp emit_checkout_full(meta) do
    :telemetry.execute(
      [:alternera, :streaming, :h1_pool, :checkout_full],
      %{system_time: System.system_time()},
      Map.delete(meta, :retry?)
    )
  end

  # The NimblePool checkout callback: runs `fun` on the checked-out conn and
  # maps its result to NimblePool's `{result, worker_instruction}` shape.
  defp run_checked_out(fun, conn, pool_pid) do
    # An exit from inside `fun` (a dead GenServer it called, a
    # `GenServer.call` timeout, …) is turned into the error shape
    # HERE so it can never be mistaken for a pool-level exit in
    # `do_transaction/4`: its `catch` maps `:timeout` to `:pool_full` and a
    # dead pool to `:noproc`, and both must mean exactly that.
    fun_result =
      try do
        fun.(conn)
      catch
        :exit, reason -> {:error, reason}
      end

    # Before handing back to the pool, transfer socket
    # ownership to the pool process. Required for the next
    # checkout to be able to use the socket — passive recv
    # from a non-owner returns :einval.
    #
    # Only matters when keeping the conn (`:ok` shape). For
    # `:close`/`:retry`/`:error`, the worker is dropped and
    # the socket gets closed by NimblePool's terminate — except a result
    # that carries the conn, which is closed here and checked in as
    # `:closed` so the terminate does not close it a second time. An exit
    # caught above carries none: a socket the fun dialed before exiting is
    # closed with this process, and its row is left open.
    case fun_result do
      {:ok, result, %H1Connection{} = updated_conn} ->
        _ = H1Connection.transfer_to(updated_conn, pool_pid)
        {{:ok, result}, {:ok, updated_conn}}

      {:close, result, %H1Connection{} = updated_conn} ->
        :ok = H1Connection.close(updated_conn)
        {{:ok, result}, :closed}

      {:close, result} ->
        {{:ok, result}, :close}

      {:retry, reason, %H1Connection{} = updated_conn} ->
        :ok = H1Connection.close(updated_conn)
        {{:retry, reason}, :closed}

      {:retry, reason} ->
        {{:retry, reason}, :close}

      {:error, reason, %H1Connection{} = updated_conn} ->
        :ok = H1Connection.close(updated_conn)
        {{:error, reason}, :closed}

      {:error, reason} ->
        {{:error, reason}, :close}

      other ->
        {{:error, {:unexpected_fun_result, other}}, :close}
    end
  end

  ## ── internals ─────────────────────────────────────────────────────────

  defp spawn_pool(key, host, port, scheme, opts) do
    {tenant_id, _, _, _, _, _, _generation} = key

    make_room(tenant_id, Keyword.get(opts, :max_pools, @max_pools_per_tenant))

    worker_args =
      [
        tenant_id: tenant_id,
        host: host,
        port: port,
        scheme: scheme
      ]
      |> maybe_put(:connect_timeout_ms, Keyword.get(opts, :connect_timeout_ms))
      |> maybe_put(:tls_opts, Keyword.get(opts, :tls_opts))
      # Carried into H1Connection.connect_opts so connect_upstream applies the
      # guard's reverse check for this reverse-trusted pool (key-isolated above).
      |> maybe_put(:reverse_trusted?, Keyword.get(opts, :reverse_trusted?))
      # Carried into H1Connection.connect_opts so the dial attaches (and
      # verifies it attached) exactly the identity this pool is keyed on.
      |> maybe_put(:client_identity_fp, Keyword.get(opts, :client_identity_fp))

    pool_opts = [
      worker: {H1NimbleWorker, worker_args},
      pool_size: Keyword.get(opts, :size, default_size()),
      max_idle_time: :infinity,
      lazy: true,
      name: {:via, Registry, {H1PoolRegistry, key}}
    ]

    child_spec = %{
      id: {:h1_pool, key},
      start: {NimblePool, :start_link, [pool_opts]},
      restart: :temporary,
      type: :worker,
      shutdown: 5_000
    }

    case DynamicSupervisor.start_child(H1PoolSupervisor, child_spec) do
      {:ok, pid} ->
        # Stamped at birth so the pool is the tenant's most recently used
        # one: a spawn racing this one evicts an older pool, not the pool
        # this caller is about to check out from.
        H1PoolSweeper.mark_activity(pid)
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Keeps the tenant below `max_pools` before a spawn by terminating its
  # idle pools, least recently used first. A caller that acquired an evicted
  # pool and has not checked out yet sees `:noproc` and re-acquires
  # (`transaction/4`).
  defp make_room(tenant_id, max_pools) do
    pids =
      Registry.select(H1PoolRegistry, [
        {{{:"$1", :_, :_, :_, :_, :_, :_}, :"$2", :_}, [{:==, :"$1", tenant_id}], [:"$2"]}
      ])

    excess = length(pids) - max(max_pools, 1) + 1

    if excess > 0 do
      pids
      |> Enum.filter(&H1PoolSweeper.idle?/1)
      |> Enum.sort_by(&(H1PoolSweeper.last_activity(&1) || 0))
      |> Enum.take(excess)
      |> Enum.each(&terminate_pool/1)
    end

    :ok
  end

  defp maybe_put(kw, _key, nil), do: kw
  defp maybe_put(kw, key, value), do: Keyword.put(kw, key, value)
end
