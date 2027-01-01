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

  The key's `generation` element is the tenant's pool generation
  (`PoolManager.generation/1`). A settings save bumps it, so the next
  `acquire/5` misses the registry and spawns a pool under the new settings
  while the previous generation's pools drain (`PoolManager`).

  ## Shards

  A `NimblePool` is one process, and every checkout and checkin of its
  connections passes through it, one request at a time. One process per
  origin capped an origin at about 20,000 requests a second on an 18-core
  machine that was otherwise idle (measured 2026-12-30). So the connections
  of one origin are split over up to `@max_shards` pool processes, the
  shards, each a `NimblePool` of its own under a key that ends in the
  shard's index. `shard_sizes/1` gives the split: the size is divided as
  evenly as it goes, a shard has at least `@min_shard_size` connections, and
  the shards' sizes add up to the size, so an origin is never dialed more
  often than its size allows. A size under twice `@min_shard_size` is one
  shard.

  A caller prefers the shard its pid hashes to, so a keep-alive client
  stays with one shard. Each shard counts its callers in flight (an
  `:atomics` cell, kept with the shard's size as its value in the
  registry). A caller whose preferred shard is not running, or has as many
  callers as connections, takes the running shard with the most connections
  to spare instead, and a shard is spawned only when no running one has
  any. So shards open with the load: an origin that never has more callers
  at once than one shard has connections stays one process and reuses one
  set of connections, whichever processes call. Once more shards run, calls
  spread over them, and an origin that then goes quiet can hold a warm
  connection in each until `H1PoolSweeper` terminates the idle ones.

  `acquire/5` only reads the count, so callers that arrive together can
  pick the same shard. `transaction/4` settles it: it raises the count, and
  a caller that finds itself past the shard's connections takes its count
  back and claims a place on a running shard of the same origin that has
  one, or, through `:reacquire`, on the shard a fresh `acquire/5` names
  (one not spawned yet included). Only when no shard has a connection to
  spare does it queue, on the shard it came with. A caller therefore never
  waits for a connection while another shard of its origin has one idle.

  A caller killed inside its transaction never lowers the count.
  `H1PoolSweeper` lowers it for the caller, when its pass finds the caller's
  busy row and the caller dead (`forget_caller/1`).

  ## Pools per tenant

  The bound below counts origins: an origin's shards are one pool to it,
  evicted together.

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
  @max_shards 8
  @min_shard_size 4

  @doc "Workers per pool key when the tenant sets no `streaming_h1_pool_size`."
  @spec default_size() :: pos_integer()
  def default_size, do: Defaults.streaming_h1_pool_size()

  @doc """
  The connections of each shard of a pool of `size` connections (see
  "Shards" in the module documentation): `shard_sizes(16)` is `{4, 4, 4, 4}`,
  `shard_sizes(7)` is `{7}`, `shard_sizes(1024)` is eight shards of 128.
  """
  @spec shard_sizes(pos_integer()) :: tuple()
  def shard_sizes(size) when is_integer(size) and size > 0 do
    shards = size |> div(@min_shard_size) |> min(@max_shards) |> max(1)
    base = div(size, shards)
    extra = rem(size, shards)

    0..(shards - 1)
    |> Enum.map(fn shard -> if shard < extra, do: base + 1, else: base end)
    |> List.to_tuple()
  end

  @doc """
  Pools one tenant may hold before a spawn evicts its least recently used
  idle pool (see "Pools per tenant" in the module documentation). A pool's
  shards count as one.
  """
  @spec max_pools_per_tenant() :: pos_integer()
  def max_pools_per_tenant, do: @max_pools_per_tenant

  @type dial_class ::
          boolean() | :reserved | {:site, site_id :: binary(), size :: pos_integer()}

  @type key ::
          {tenant_id :: binary() | nil, host :: binary(), port :: pos_integer(),
           scheme :: :http | :https, dial_class(), client_identity_fp :: binary() | nil,
           generation :: non_neg_integer(), shard :: non_neg_integer()}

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

    origin =
      {tenant_id, host, port, scheme, dial_class, client_identity_fp,
       PoolManager.generation(tenant_id)}

    sizes = opts |> Keyword.get(:size, default_size()) |> shard_sizes()
    preferred = :erlang.phash2(self(), tuple_size(sizes))

    case shard_load(origin, preferred) do
      {pid, in_flight} when in_flight < elem(sizes, preferred) ->
        {:ok, pid}

      _full_or_not_running ->
        acquire_spare(origin, sizes, opts)
    end
  end

  # The shard's pid and its callers in flight, or `:none` when it is not
  # running.
  #
  # The registry drops a dead pool's entry asynchronously (its monitor
  # fires after the exit), so a lookup right after `stop_tenant/1` — the
  # `:noproc` re-acquire in `transaction/4` is exactly that moment — can
  # still hand back the dead pid. Treat it as a miss; `spawn_pool/4`
  # resolves the race with the registry via `:already_started`.
  defp shard_load(origin, shard) do
    case Registry.lookup(H1PoolRegistry, Tuple.insert_at(origin, 7, shard)) do
      [{pid, {in_flight, _size, _shards}}] ->
        if Process.alive?(pid), do: {pid, :atomics.get(in_flight, 1)}, else: :none

      [] ->
        :none
    end
  end

  # The preferred shard is not running or has a caller on every connection.
  # A running shard with a connection to spare comes first, the one with the
  # most (the lowest of equals): its connections are dialed already, and a
  # pool that one shard serves stays one process and reuses one set of
  # connections, as it did before shards. Then the lowest shard nobody has
  # spawned. With every shard running and full the caller queues on the
  # least full one.
  defp acquire_spare(origin, sizes, opts) do
    shards =
      for shard <- 0..(tuple_size(sizes) - 1) do
        case shard_load(origin, shard) do
          {pid, in_flight} -> {elem(sizes, shard) - in_flight, -shard, pid}
          :none -> {:not_running, shard, nil}
        end
      end

    {not_running, running} = Enum.split_with(shards, &match?({:not_running, _, _}, &1))

    case {Enum.max(running, fn -> nil end), not_running} do
      {{free, _shard, pid}, _} when free > 0 -> {:ok, pid}
      {_none_to_spare, [{:not_running, shard, nil} | _]} -> spawn_pool(origin, shard, sizes, opts)
      {{_free, _shard, pid}, []} -> {:ok, pid}
    end
  end

  @doc """
  Enumerate every H1 pool currently registered. Returns one map per
  pool — used by the UI/API observability surfaces to render the
  streaming substrate's pool inventory. A pool split into shards is one
  entry, with the pid of its lowest running shard.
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
    H1PoolRegistry
    |> Registry.select([
      {{{:"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7", :"$8"}, :"$9", :_}, [],
       [
         {{{{:"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7"}}, :"$8",
           %{
             tenant_id: :"$1",
             host: :"$2",
             port: :"$3",
             scheme: :"$4",
             client_identity_fp: :"$6",
             pid: :"$9"
           }}}
       ]}
    ])
    |> Enum.sort()
    |> Enum.dedup_by(fn {origin, _shard, _pool} -> origin end)
    |> Enum.map(fn {_origin, _shard, pool} -> pool end)
  end

  @doc """
  Forcibly terminate every H1 pool for `tenant_id`, whatever its
  generation. Behind the tenant page's "Force Apply Pools" and the protocol
  settings save. A request in flight keeps its connection and finishes
  (`H1NimbleWorker.terminate_pool/2`); one still queued for a connection gets
  `:noproc`. Returns the count of pools terminated.
  """
  @spec stop_tenant(binary() | nil) :: non_neg_integer()
  def stop_tenant(tenant_id) do
    pids =
      Registry.select(H1PoolRegistry, [
        {{{:"$1", :_, :_, :_, :_, :_, :_, :_}, :"$2", :_}, [{:==, :"$1", tenant_id}], [:"$2"]}
      ])

    Enum.each(pids, &terminate_pool/1)

    length(pids)
  end

  @doc "The tenant ids with a pool on this node, without repeats (no `nil`)."
  @spec pooled_tenant_ids() :: [String.t()]
  def pooled_tenant_ids do
    H1PoolRegistry
    |> Registry.select([
      {{{:"$1", :_, :_, :_, :_, :_, :_, :_}, :_, :_}, [{:is_binary, :"$1"}], [:"$1"]}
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
      {{{:"$1", :_, :_, :_, :_, :_, :"$2", :_}, :"$3", :_},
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

    reacquire = Keyword.get(opts, :reacquire)
    run = &do_transaction(&1, fun, wait, _retries_left = 1, meta)

    case with_place(pool_pid, reacquire, run) do
      {:error, :noproc} when is_function(reacquire, 0) ->
        reacquire_and_run(reacquire, run)

      other ->
        other
    end
  end

  # Runs `run` on the shard this caller has a place on: `pool_pid`, or
  # another shard of the same origin when `pool_pid` has a caller on every
  # connection ("Shards" in the module documentation). The caller is counted
  # in flight on that shard for as long as `run` takes, its queueing and a
  # `{:retry, _}`'s second checkout included.
  #
  # `run` writes the caller's busy row first thing (`do_transaction/5`), which
  # is what lets `H1PoolSweeper` give the place back for a caller killed
  # later, queued or not. A caller killed between the two keeps its place
  # until the shard is terminated. The other order leaves the same few
  # instructions, with a row and no place, and the sweeper would then give
  # back a place nobody took.
  defp with_place(pool_pid, reacquire, run) do
    {pool_pid, in_flight} = claim_place(pool_pid, reacquire)

    try do
      run.(pool_pid)
    after
      if in_flight, do: :atomics.sub(in_flight, 1, 1)
    end
  end

  defp claim_place(pool_pid, reacquire) do
    case shard_of(pool_pid) do
      nil ->
        # Gone: the checkout answers `:noproc`.
        {pool_pid, nil}

      {key, in_flight, size, shards} ->
        if claim(in_flight, size) do
          {pool_pid, in_flight}
        else
          case claim_spare(key, pool_pid, shards, reacquire) do
            nil ->
              # No shard has a connection to spare: queue here.
              :atomics.add(in_flight, 1, 1)
              {pool_pid, in_flight}

            place ->
              place
          end
        end
    end
  end

  # A place on the shard, unless that makes more callers than connections.
  defp claim(in_flight, size) do
    if :atomics.add_get(in_flight, 1, 1) <= size do
      true
    else
      :atomics.sub(in_flight, 1, 1)
      false
    end
  end

  # A place on another shard of the origin: a running one first, then, when
  # not every shard runs yet, the one a fresh `acquire/5` spawns. Callers
  # that arrive together are all named the same new shard and only as many
  # as it has connections get a place, so the rest ask again, at most once
  # per shard. With every shard running and full there is nothing to ask
  # for, which is the usual answer for a pool under more load than it has
  # connections and costs it one registry lookup per shard.
  defp claim_spare(key, pool_pid, shards, reacquire, tries \\ @max_shards)

  defp claim_spare(_key, _pool_pid, _shards, _reacquire, 0), do: nil

  defp claim_spare(key, pool_pid, shards, reacquire, tries) do
    case claim_running(key, pool_pid, shards) do
      {_pid, _in_flight} = place ->
        place

      running when running < shards and is_function(reacquire, 0) ->
        case claim_reacquired(pool_pid, reacquire) do
          :taken -> claim_spare(key, pool_pid, shards, reacquire, tries - 1)
          place_or_nil -> place_or_nil
        end

      _all_running_or_no_reacquire ->
        nil
    end
  end

  # A place on a running shard other than `pool_pid`, or how many shards of
  # the origin run, `pool_pid` included.
  defp claim_running(key, pool_pid, shards) do
    Enum.reduce_while(0..(shards - 1), 0, fn shard, running ->
      case Registry.lookup(H1PoolRegistry, put_elem(key, 7, shard)) do
        [{^pool_pid, _}] ->
          {:cont, running + 1}

        [{pid, {in_flight, size, _shards}}] ->
          if claim(in_flight, size), do: {:halt, {pid, in_flight}}, else: {:cont, running + 1}

        [] ->
          {:cont, running}
      end
    end)
  end

  # The place on the shard `reacquire` names, `:taken` when others took its
  # last one first, nil when it names no other shard.
  defp claim_reacquired(pool_pid, reacquire) do
    with {:ok, pid} when pid != pool_pid <- reacquire.(),
         {_key, in_flight, size, _shards} <- shard_of(pid) do
      if claim(in_flight, size), do: {pid, in_flight}, else: :taken
    else
      {:error, reason} ->
        Logger.warning(
          "[H1ConnectionPool] no other shard for a caller of full #{inspect(pool_pid)}: " <>
            "acquire answered #{inspect(reason)}; queueing on it"
        )

        nil

      _none ->
        nil
    end
  end

  # The shard's key, its count of callers in flight, its size and how many
  # shards its origin has; nil for a pool that is gone.
  defp shard_of(pool_pid) do
    with [key] <- Registry.keys(H1PoolRegistry, pool_pid),
         [{^pool_pid, {in_flight, size, shards}}] <- Registry.lookup(H1PoolRegistry, key) do
      {key, in_flight, size, shards}
    else
      _gone -> nil
    end
  end

  @doc """
  Takes a caller that died inside its transaction out of the shard's count
  of callers in flight: the `after` block that does it never ran. Called by
  `H1PoolSweeper` for each busy row it prunes for a dead caller.
  """
  @spec forget_caller(pid()) :: :ok
  def forget_caller(pool_pid) do
    case shard_of(pool_pid) do
      {_key, in_flight, _size, _shards} -> :atomics.sub(in_flight, 1, 1)
      nil -> :ok
    end
  end

  defp reacquire_and_run(reacquire, run) do
    case reacquire.() do
      {:ok, fresh_pool} ->
        Logger.warning(
          "[H1ConnectionPool] pool gone before checkout; re-acquired #{inspect(fresh_pool)} " <>
            "and running the exchange once"
        )

        with_place(fresh_pool, nil, run)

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
      {result, left_open, ref} =
        NimblePool.checkout!(
          pool_pid,
          :checkout,
          fn {_pool, ref} = from, %H1Connection{} = conn ->
            emit_checkout_wait(meta, System.monotonic_time(:microsecond) - queued_at)
            {result, left_open, checkin} = run_checked_out(fun, usable(conn, from), from)
            {{result, left_open, ref}, checkin}
          end,
          checkout_timeout_ms
        )

      close_if_given(left_open, ref, pool_pid)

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

  # The checked-out conn, or a new one to dial in its place when it cannot
  # carry a request (`H1Connection.check_reuse/1`). The caller keeps its
  # checkout: one that went back to the queue would wait behind the others,
  # and could draw a closed connection every time.
  defp usable(conn, from) do
    case H1Connection.check_reuse(conn) do
      :ok ->
        conn

      {:error, reason} ->
        log_unusable(conn, reason)
        :ok = H1Connection.close(conn)
        fresh = H1Connection.new(conn.connect_opts)
        NimblePool.update(from, {:replaced, fresh})
        fresh
    end
  end

  defp log_unusable(conn, {:unread_bytes, size}) do
    Logger.warning(
      "[H1ConnectionPool] #{conn.host}:#{conn.port} sent #{size} bytes after its last " <>
        "response; closing the pooled connection"
    )
  end

  defp log_unusable(conn, reason) do
    Logger.debug(
      "[H1ConnectionPool] #{conn.host}:#{conn.port} closed its pooled connection " <>
        "(#{inspect(reason)}); dialing another"
    )
  end

  # A pool that stopped while the caller had the connection gave it to the
  # caller and says so (`H1NimbleWorker.terminate_pool/2`). Nobody reads what
  # the caller checked in, so what it left open for the pool is closed here.
  # Only then: a connection the pool did take back may be another caller's.
  # A pool that was killed gives nothing away: the sockets it owned closed with
  # it, and one this caller dialed and had not handed over closes with the caller.
  defp close_if_given(left_open, ref, pool_pid) do
    unless running?(pool_pid) do
      monitor = Process.monitor(pool_pid)
      receive do: ({:DOWN, ^monitor, _, _, _} -> :ok)

      receive do
        {H1NimbleWorker, :given, ^ref} -> left_open && H1Connection.close(left_open)
      after
        0 -> :ok
      end
    end

    :ok
  end

  # The checkin for a conn the fun wants kept: the conn, ready to idle in the
  # pool, or `:closed` for one that could not be made so. Before it, the conn
  # left open.
  defp keep(%H1Connection{} = conn, from) do
    case return_to_pool(H1Connection.mark_returned_to_pool(conn), from) do
      {:ok, idle_conn} ->
        {idle_conn, {:ok, idle_conn}}

      {:error, reason} ->
        # The pool stopped meanwhile, or the upstream closed while the answer
        # was read. The exchange is done; only the connection is not kept.
        Logger.debug(
          "[H1ConnectionPool] #{conn.host}:#{conn.port} not returned to its pool " <>
            "(#{inspect(reason)}); closing the connection"
        )

        :ok = H1Connection.close(conn)
        {nil, :closed}
    end
  end

  # Everything a connection needs before it idles in its pool, done here in
  # the caller so that the pool process, which every caller of the shard
  # waits on, does none of it: the idle stamp, the byte counts and, for a
  # connection this caller dialed, the socket's ownership. The pool owns every
  # other one already, so a reused connection costs no ownership change.
  #
  # The socket is left passive: the pool watches it for a close only once it
  # has idled a while (`H1NimbleWorker`), and the next caller checks it before
  # it sends anything (`H1Connection.check_reuse/1`).
  #
  # The pool learns of a connection this caller dialed before it owns the
  # socket, so that it closes it should the caller be killed in between.
  defp return_to_pool(%H1Connection{socket: nil} = conn, _from), do: {:ok, conn}

  defp return_to_pool(%H1Connection{socket_owner: pool_pid} = conn, {pool_pid, _ref}),
    do: {:ok, conn}

  defp return_to_pool(%H1Connection{} = conn, {pool_pid, _ref} = from) do
    if running?(pool_pid) do
      NimblePool.update(from, {:dialed, conn})
      H1Connection.hand_to(conn, pool_pid)
    else
      {:error, :pool_gone}
    end
  end

  # A pool leaves the registry as it stops, before it ends; one that was
  # killed is still listed for a moment.
  defp running?(pool_pid),
    do: Process.alive?(pool_pid) and Registry.keys(H1PoolRegistry, pool_pid) != []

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
  # maps its result to NimblePool's `{result, worker_instruction}` shape, with
  # the conn this leaves open for the pool, nil for none, in between.
  defp run_checked_out(fun, conn, from) do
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

    # A kept conn (`:ok` shape) is made ready to idle first (`keep/2`). For
    # `:close`/`:retry`/`:error`, the worker is dropped and
    # the socket gets closed by NimblePool's terminate — except a result
    # that carries the conn, which is closed here and checked in as
    # `:closed` so the terminate does not close it a second time. An exit
    # caught above carries none: a socket the fun dialed before exiting is
    # closed with this process, and its row is left open.
    case fun_result do
      {:ok, result, %H1Connection{} = updated_conn} ->
        {left_open, checkin} = keep(updated_conn, from)
        {{:ok, result}, left_open, checkin}

      {:close, result, %H1Connection{} = updated_conn} ->
        :ok = H1Connection.close(updated_conn)
        {{:ok, result}, nil, :closed}

      {:close, result} ->
        {{:ok, result}, conn, :close}

      {:retry, reason, %H1Connection{} = updated_conn} ->
        :ok = H1Connection.close(updated_conn)
        {{:retry, reason}, nil, :closed}

      {:retry, reason} ->
        {{:retry, reason}, conn, :close}

      {:error, reason, %H1Connection{} = updated_conn} ->
        :ok = H1Connection.close(updated_conn)
        {{:error, reason}, nil, :closed}

      {:error, reason} ->
        {{:error, reason}, conn, :close}

      other ->
        {{:error, {:unexpected_fun_result, other}}, conn, :close}
    end
  end

  ## ── internals ─────────────────────────────────────────────────────────

  defp spawn_pool(origin, shard, sizes, opts) do
    {tenant_id, host, port, scheme, _, _, _generation} = origin
    key = Tuple.insert_at(origin, 7, shard)

    make_room(origin, Keyword.get(opts, :max_pools, @max_pools_per_tenant))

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
      pool_size: elem(sizes, shard),
      max_idle_time: :infinity,
      lazy: true,
      # The value is the shard's count of callers in flight, its size and
      # how many shards the origin has ("Shards" in the module documentation).
      name:
        {:via, Registry,
         {H1PoolRegistry, key,
          {:atomics.new(1, signed: true), elem(sizes, shard), tuple_size(sizes)}}}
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
  defp make_room(origin, max_pools) do
    tenant_id = elem(origin, 0)

    pools =
      H1PoolRegistry
      |> Registry.select([
        {{{:"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7", :_}, :"$8", :_},
         [{:==, :"$1", tenant_id}],
         [{{{{:"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7"}}, :"$8"}}]}
      ])
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    # Another shard of a pool that is running takes no room: the bound
    # counts origins.
    excess =
      if is_map_key(pools, origin), do: 0, else: map_size(pools) - max(max_pools, 1) + 1

    if excess > 0 do
      pools
      |> Map.values()
      |> Enum.filter(fn shards -> Enum.all?(shards, &H1PoolSweeper.idle?/1) end)
      |> Enum.sort_by(fn shards ->
        shards |> Enum.map(&(H1PoolSweeper.last_activity(&1) || 0)) |> Enum.max()
      end)
      |> Enum.take(excess)
      |> Enum.each(fn shards -> Enum.each(shards, &terminate_pool/1) end)
    end

    :ok
  end

  defp maybe_put(kw, _key, nil), do: kw
  defp maybe_put(kw, key, value), do: Keyword.put(kw, key, value)
end
