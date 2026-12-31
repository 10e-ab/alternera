defmodule Alternera.Proxy.ConnectionAdmission do
  @moduledoc """
  Controls admission of new connections to prevent overload.

  This module tracks:
  - Concurrent connections in handshake phase
  - Total pending connections
  - Connection rejection metrics
  - Per-tenant connection quotas (two-phase admission)

  When the system is overloaded, new connections are rejected early
  (before expensive TLS handshake) to prevent cascading failures.

  ## Two-Phase Admission

  Since tenant identity is only known after authentication:

  1. **Phase 1 (existing):** Global limits checked at TCP accept time for DOS protection
  2. **Phase 2 (new):** Per-tenant quota checked after authentication via `claim_tenant_slot/1`

  ## Fair share of the handshake pool

  The handshake pool is shared by both front doors. When it is full, an
  address holding less than its fair share (pool size divided by the
  addresses holding tokens, requester included) reclaims the oldest pending
  token of the biggest holder: its socket is closed and the newcomer admitted.
  One address alone still gets the whole pool; one address filling it with
  silent connections (each holds a reverse TLS token for the 10 s hello wait)
  can no longer refuse everyone else. Handlers end the handshake phase with
  the synchronous `complete_handshake/1`, after which a token is never
  reclaimed.
  """

  use GenServer
  require Logger

  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Settings
  alias Alternera.Settings.Defaults

  # ETS table for tenant connection counts
  @tenant_connections_table :tenant_connection_counts
  # ETS table for tracking which PIDs have claimed which tenant slots
  @tenant_pid_table :tenant_connection_pids
  # Reverse index of @tenant_pid_table (pid -> tenant_id). A pid holds at most
  # one tenant slot (claim_tenant_slot releases any other tenant's slot first),
  # so this is a plain set keyed by pid. It exists because the open/close hot
  # path releases by pid alone — matching {{:"$1", pid}, :_} on the composite
  # key can't use the key hash and degrades to a full-table scan.
  @pid_tenant_table :tenant_connection_pid_index
  # ETS table for per-IP connection counts (pre-auth flood protection)
  @ip_connection_counts_table :ip_connection_counts
  # ETS table for tracking which PIDs have claimed which IP slots
  @ip_pid_table :ip_connection_pids
  # Reverse index of @ip_pid_table (pid -> ip_key), for the same reason as
  # @pid_tenant_table: a DOWN carries the pid, and matching {{:"$1", pid}, ref}
  # on the composite key scans the whole table. That scan ran for EVERY DOWN
  # this process received — and it received one per monitor per connection
  # close, released or not (see demonitor/1). Measured 2026-09-19, 1,000
  # closes with N other connections open: 69 reductions per close at N=0,
  # 4,000 at 1,000, 36,017 (276 µs) at 10,000, 196,005 (1.7 ms) at 50,000 —
  # in the process every new connection makes a 1 s-timeout call to. With
  # the index it is 18 reductions per close at every N.
  # A :bag, because nothing stops one pid claiming slots for two addresses.
  @pid_ip_table :ip_connection_pid_index
  # Connections that have not authenticated yet, per address, plus one row
  # keyed `:total`. A row is removed when its count reaches zero, so the
  # table's size (less the total row) is the number of addresses that hold
  # such connections. See `unauthenticated_share_exceeded?/2`.
  @unauth_counts_table :unauthenticated_connection_counts
  # Which address an unauthenticated connection's process counts against:
  # {pid, ip_key}. Taken out when the connection authenticates or ends.
  @unauth_pid_table :unauthenticated_connection_pids
  # Reverse door: open client connections per site, for a site's own
  # `max_concurrent_connections`. Key: site_id, value: count.
  @site_connections_table :reverse_site_connection_counts
  # Which site a connection's process holds a slot for: {pid, site_id,
  # monitor_ref}. A reverse connection belongs to one site for its life, so
  # this is a set keyed by pid, and the DOWN handler finds the slot by it.
  @pid_site_table :reverse_site_connection_pids

  # How long `request_admission/2` waits, and how much earlier the server
  # stops admitting for that caller (see `request_admission/2`). The wait is
  # read through `ScopedEnv` (`:connection_admission_timeout_ms`, unset in
  # every config), so a test can shorten it for its own calls.
  @admission_timeout_ms 1_000
  @admission_margin_ms 100

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Request admission for a new connection.
  Returns {:ok, token} if admitted, {:error, :overloaded} if rejected.

  The token must be returned via release_handshake/1 when handshake completes.
  """
  @spec request_admission() :: {:ok, reference()} | {:error, :overloaded}
  def request_admission, do: request_admission(nil)

  @doc """
  Request admission, carrying connection metadata (currently the client IP) so
  that overload rejections can be correlated to the originating connection in
  the logs, mirroring the `con_id`/client metadata attached elsewhere.
  """
  @spec request_admission(binary() | nil) :: {:ok, reference()} | {:error, :overloaded}
  def request_admission(conn_meta), do: request_admission(conn_meta, nil)

  @doc """
  Request admission for a connection whose raw socket is `socket`.

  Passing the socket makes the token reclaimable: when the pool is full and a
  client arrives holding less than its fair share, the admission server closes
  the oldest pending connection of the address holding the most tokens and
  hands its token to the newcomer (see "Fair share under contention" in
  `handle_call/3`). The holder sees its socket closed and fails through its
  own error path. A token stops being reclaimable once `complete_handshake/1`
  returns.
  """
  @spec request_admission(binary() | nil, port() | nil) ::
          {:ok, reference()} | {:error, :overloaded}
  def request_admission(conn_meta, socket) do
    # The server refuses a request it reaches after `deadline`: by then this
    # call may have timed out, and a token admitted for a caller that gave up
    # is never handed on. The AcceptWorker that called never dies, so its
    # monitor does not free the token either. The margin keeps a token the
    # server does grant arriving while the caller still waits.
    timeout_ms = Alternera.ScopedEnv.get(:connection_admission_timeout_ms, @admission_timeout_ms)
    # A tenth of a wait shorter than ten margins, so a short override still
    # leaves the server time to admit.
    margin_ms = min(@admission_margin_ms, div(timeout_ms, 10))
    deadline = System.monotonic_time(:millisecond) + timeout_ms - margin_ms

    GenServer.call(
      __MODULE__,
      {:request_admission, conn_meta, socket, deadline},
      timeout_ms
    )
  catch
    :exit, {:timeout, _} ->
      Logger.warning(
        "[ConnectionAdmission] Admission request timed out - rejecting#{conn_suffix(conn_meta)}"
      )

      {:error, :overloaded}

    :exit, {:noproc, _} ->
      # Admission controller not running - allow through
      {:ok, make_ref()}
  end

  @doc """
  Release a handshake token when handshake completes (success or failure).
  """
  @spec release_handshake(reference()) :: :ok
  def release_handshake(token) do
    GenServer.cast(__MODULE__, {:release_handshake, token})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Release a handshake token synchronously at the end of the handshake phase,
  before the connection starts real work.

  `release_handshake/1` is a cast, so the admission server could still reclaim
  the token — and close the socket — after the handler has moved on. Once this
  call returns the token is gone and the connection can no longer be reclaimed.
  """
  @spec complete_handshake(reference()) :: :ok
  def complete_handshake(token) do
    GenServer.call(__MODULE__, {:release_handshake, token}, 5000)
  catch
    :exit, {:noproc, _} ->
      :ok

    :exit, reason ->
      Logger.warning(
        "[ConnectionAdmission] Synchronous handshake release failed: #{inspect(reason)} " <>
          "— falling back to an async release"
      )

      release_handshake(token)
  end

  @doc """
  Transfer a handshake token from the caller (AcceptWorker) to the handler process.

  This updates the monitored PID so that if the handler is killed externally
  (e.g. by ConnectionTracker.cleanup_stale/0), the DOWN monitor fires for the
  correct PID and the token is automatically released.
  """
  @spec transfer_to_handler(reference(), pid()) :: :ok
  def transfer_to_handler(token, handler_pid) do
    GenServer.cast(__MODULE__, {:transfer_to_handler, token, handler_pid})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Get current admission stats.
  """
  @spec stats() :: map()
  def stats do
    GenServer.call(__MODULE__, :stats, 1000)
  catch
    :exit, _ -> %{pending_handshakes: 0, total_admitted: 0, total_rejected: 0}
  end

  # Pre-auth per-IP connection limiting

  @doc """
  Request admission for a connection from a specific IP address.
  This is called AFTER request_admission() succeeds, to enforce per-IP limits.

  Returns :ok if admitted, {:error, :ip_limit_exceeded} if the IP has too many connections:
  more than `max_connections_per_ip`, or, while the node's unauthenticated
  connections are at their budget (half of `max_total_connections`), its
  share of that budget (`unauthenticated_share_exceeded?/2`).

  The calling process is monitored - when it dies, the IP slot is automatically released.
  """
  @spec request_admission_for_ip(tuple() | binary()) :: :ok | {:error, :ip_limit_exceeded}
  def request_admission_for_ip(client_ip) do
    request_admission_for_ip(client_ip, self())
  end

  @doc """
  Request admission for a connection from a specific IP on behalf of a process.
  """
  @spec request_admission_for_ip(tuple() | binary(), pid(), keyword()) ::
          :ok | {:error, :ip_limit_exceeded}
  def request_admission_for_ip(client_ip, pid, opts \\ []) when is_pid(pid) do
    ip_key = normalize_ip(client_ip)

    max_per_ip =
      :persistent_term.get(
        {__MODULE__, :max_connections_per_ip},
        get_config(:max_connections_per_ip)
      )

    # Optimistic atomic claim — same pattern as claim_tenant_slot/2: increment
    # first (atomic), reject and roll back on overshoot. Closes the
    # check-then-act TOCTOU where a burst from one IP could all read the same
    # pre-increment count and all pass the limit check. (A non-integer return
    # means the counter table is gone — degrade to allowing rather than
    # rejecting, matching get_ip_connection_count's missing-table behavior.)
    case increment_ip_count(ip_key) do
      new_count when is_integer(new_count) and new_count > max_per_ip ->
        decrement_ip_count(ip_key)

        Logger.warning(
          "[ConnectionAdmission] Per-IP limit exceeded for #{ip_key}: " <>
            "#{new_count - 1}/#{max_per_ip}"
        )

        emit_ip_rejection_telemetry(ip_key, new_count - 1, max_per_ip)
        {:error, :ip_limit_exceeded}

      _ ->
        budget = Keyword.get(opts, :unauthenticated_budget) || unauthenticated_budget()

        if unauthenticated_share_exceeded?(ip_key, budget) do
          decrement_ip_count(ip_key)

          Logger.warning(
            "[ConnectionAdmission] Unauthenticated connections are at their budget " <>
              "(#{budget}) and #{ip_key} holds its share of it: refusing"
          )

          emit_ip_rejection_telemetry(ip_key, unauthenticated_count(ip_key), budget)
          {:error, :ip_limit_exceeded}
        else
          register_ip_pid(ip_key, pid)
          note_unauthenticated(ip_key, pid)
          :ok
        end
    end
  end

  @doc """
  The connection `pid` has an identity now: it leaves the count of
  unauthenticated connections. Called where a connection is tagged with its
  tenant (`ConnectionTracker.set_tenant/2`), on every door. Idempotent.
  """
  @spec mark_authenticated(pid()) :: :ok
  def mark_authenticated(pid \\ self()) when is_pid(pid) do
    case :ets.take(@unauth_pid_table, pid) do
      [{^pid, ip_key}] -> drop_unauthenticated(ip_key)
      [] -> :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Connections on this node that have not authenticated yet.
  """
  @spec unauthenticated_connection_count() :: non_neg_integer()
  def unauthenticated_connection_count, do: unauthenticated_count(:total)

  @doc """
  Raises the connections one address may hold to `limit`, until
  `restore_max_connections_per_ip/0` or a restart. For load tests, whose
  clients all come from one address. A configured limit above `limit` stays.
  """
  @spec raise_max_connections_per_ip(pos_integer()) :: :ok
  def raise_max_connections_per_ip(limit) when is_integer(limit) and limit > 0 do
    put_max_connections_per_ip(max(limit, get_config(:max_connections_per_ip)))
  end

  @doc "Puts the configured connections per address back."
  @spec restore_max_connections_per_ip() :: :ok
  def restore_max_connections_per_ip,
    do: put_max_connections_per_ip(get_config(:max_connections_per_ip))

  defp put_max_connections_per_ip(limit),
    do: :persistent_term.put({__MODULE__, :max_connections_per_ip}, limit)

  @doc """
  Empty the unauthenticated-connection counts. For tests.
  """
  @spec reset_unauthenticated_counts() :: :ok
  def reset_unauthenticated_counts do
    :ets.delete_all_objects(@unauth_counts_table)
    :ets.delete_all_objects(@unauth_pid_table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Release an IP connection slot. Call this when connection closes.
  Note: This is also called automatically when the process dies.
  """
  @spec release_ip_slot(tuple() | binary()) :: :ok
  def release_ip_slot(client_ip) do
    release_ip_slot(client_ip, self())
  end

  @doc """
  Release an IP connection slot for a specific process.
  """
  @spec release_ip_slot(tuple() | binary(), pid()) :: :ok
  def release_ip_slot(client_ip, pid) when is_pid(pid) do
    ip_key = normalize_ip(client_ip)

    if unregister_ip_pid(ip_key, pid) do
      decrement_ip_count(ip_key)
    end

    mark_authenticated(pid)
  end

  @doc """
  Get current connection count for an IP address.
  """
  @spec get_ip_connection_count(binary()) :: non_neg_integer()
  def get_ip_connection_count(ip_key) when is_binary(ip_key) do
    if ip_table_exists?() do
      case :ets.lookup(@ip_connection_counts_table, ip_key) do
        [{^ip_key, count}] -> count
        [] -> 0
      end
    else
      0
    end
  rescue
    ArgumentError -> 0
  end

  # Phase 2: Per-tenant connection quota functions

  @doc """
  Claim a connection slot for a tenant. Call this after authentication.
  Returns :ok if within quota, {:error, :tenant_quota_exceeded} if quota exceeded.

  The calling process is monitored - when it dies, the slot is automatically released.
  """
  @spec claim_tenant_slot(String.t() | nil) :: :ok | {:error, :tenant_quota_exceeded}
  def claim_tenant_slot(nil), do: :ok

  def claim_tenant_slot(tenant_id) when is_binary(tenant_id) do
    claim_tenant_slot(tenant_id, self())
  end

  @doc """
  Claim a connection slot for a tenant on behalf of a specific process.
  """
  @spec claim_tenant_slot(String.t() | nil, pid()) :: :ok | {:error, :tenant_quota_exceeded}
  def claim_tenant_slot(nil, _pid), do: :ok

  def claim_tenant_slot(tenant_id, pid) when is_binary(tenant_id) and is_pid(pid) do
    # A tenant slot is claimed after authentication: whatever the outcome
    # below, this connection has an identity.
    mark_authenticated(pid)

    # Keep-alive reuse: this process already holds a slot for this tenant.
    # Idempotent — never double-count a connection that re-authenticates as
    # the same tenant across multiple requests on the same socket.
    if pid_holds_tenant_slot?(tenant_id, pid) do
      :ok
    else
      # If this process previously claimed a slot for a *different* tenant on
      # the same connection (keep-alive across an auth change), release that
      # one first so a connection only ever counts against one tenant.
      release_other_tenant_slots(tenant_id, pid)

      max_connections = get_tenant_max_connections(tenant_id)

      # nil or 0 means unlimited — still track the connection.
      if is_nil(max_connections) or max_connections == 0 do
        increment_tenant_count(tenant_id)
        register_tenant_pid(tenant_id, pid)
        :ok
      else
        # Optimistic atomic claim. `:ets.update_counter` is atomic, so N
        # concurrent claims each observe a distinct post-increment value;
        # any that overshoot the cap roll back and reject. This closes the
        # check-then-act TOCTOU where a burst could all read the same
        # pre-increment count, all pass a `< max` check, and all increment
        # past `max_connections`. (A non-integer return means the counter
        # table is gone — degrade to allowing rather than rejecting.)
        case increment_tenant_count(tenant_id) do
          new_count when is_integer(new_count) and new_count > max_connections ->
            decrement_tenant_count(tenant_id)

            Logger.warning(
              "[ConnectionAdmission] Tenant quota exceeded for #{tenant_id}: " <>
                "#{new_count - 1}/#{max_connections}"
            )

            emit_tenant_rejection_telemetry(tenant_id, new_count - 1, max_connections)
            {:error, :tenant_quota_exceeded}

          _ ->
            register_tenant_pid(tenant_id, pid)
            :ok
        end
      end
    end
  end

  @doc """
  Release a connection slot for a tenant. Call this when connection closes.
  Note: This is also called automatically when the process that claimed the slot dies.
  """
  @spec release_tenant_slot(String.t() | nil) :: :ok
  def release_tenant_slot(nil), do: :ok

  def release_tenant_slot(tenant_id) when is_binary(tenant_id) do
    release_tenant_slot(tenant_id, self())
  end

  @doc """
  Release a connection slot for a specific process.
  """
  @spec release_tenant_slot(String.t() | nil, pid()) :: :ok
  def release_tenant_slot(nil, _pid), do: :ok

  def release_tenant_slot(tenant_id, pid) when is_binary(tenant_id) and is_pid(pid) do
    # Only decrement if this PID actually had a slot claimed
    if unregister_tenant_pid(tenant_id, pid) do
      decrement_tenant_count(tenant_id)
    end

    :ok
  end

  @doc """
  Release any tenant slot(s) held by a process, looked up from the PID registry.

  Used on graceful connection close, where the caller no longer threads the
  tenant_id — slot ownership now lives entirely in this module's ETS, keyed by
  pid. The DOWN monitor remains the backstop if this is never called (e.g. the
  process is killed). Both paths are idempotent: `unregister_tenant_pid/2` gates
  the decrement, so a double release is a no-op.
  """
  @spec release_all_tenant_slots(pid()) :: :ok
  def release_all_tenant_slots(pid \\ self()) when is_pid(pid) do
    release_pid_tenant_slots(pid, nil)
  end

  # Per-site connection cap (reverse door)

  @doc """
  Claim a connection slot of a reverse site for `pid`, the connection's
  process. `max` is the site's `max_concurrent_connections`; nil means the
  site has no cap of its own, and the connection is counted all the same,
  so a cap set later starts from the connections that are open.

  Returns `{:error, :site_quota_exceeded}` when the site already holds
  `max` connections on this node. The slot is released when the process
  ends, or by `release_site_slot/1`. A process that holds a slot already
  keeps the one it has.
  """
  @spec claim_site_slot(String.t(), pos_integer() | nil, pid()) ::
          :ok | {:error, :site_quota_exceeded}
  def claim_site_slot(site_id, max, pid \\ self())

  def claim_site_slot(site_id, max, pid) when is_binary(site_id) and is_pid(pid) do
    cond do
      not site_tables_exist?() ->
        :ok

      :ets.member(@pid_site_table, pid) ->
        :ok

      true ->
        # The same optimistic claim as a tenant slot: the increment is
        # atomic, and a claim that overshoots the cap takes itself back.
        count = :ets.update_counter(@site_connections_table, site_id, {2, 1}, {site_id, 0})

        if is_integer(max) and count > max do
          decrement_site_count(site_id)

          Logger.warning(
            "[ConnectionAdmission] Site connection cap reached for #{site_id}: " <>
              "#{count - 1}/#{max}"
          )

          {:error, :site_quota_exceeded}
        else
          register_site_pid(site_id, pid)
        end
    end
  rescue
    # The tables went away under the call (the server is restarting):
    # admit, as a tenant claim does.
    ArgumentError -> :ok
  end

  @doc """
  Give back the site slot `pid` holds, if any. Idempotent.
  """
  @spec release_site_slot(pid()) :: :ok
  def release_site_slot(pid \\ self()) when is_pid(pid) do
    if site_tables_exist?() do
      case :ets.take(@pid_site_table, pid) do
        [{^pid, site_id, ref}] ->
          demonitor(ref)
          decrement_site_count(site_id)

        [] ->
          :ok
      end
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Open client connections of a reverse site on this node.
  """
  @spec get_site_connection_count(String.t()) :: non_neg_integer()
  def get_site_connection_count(site_id) when is_binary(site_id) do
    case :ets.lookup(@site_connections_table, site_id) do
      [{^site_id, count}] -> count
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  Get current connection count for a tenant.
  """
  @spec get_tenant_connection_count(String.t()) :: non_neg_integer()
  def get_tenant_connection_count(tenant_id) when is_binary(tenant_id) do
    if tenant_table_exists?() do
      case :ets.lookup(@tenant_connections_table, tenant_id) do
        [{^tenant_id, count}] -> count
        [] -> 0
      end
    else
      0
    end
  rescue
    ArgumentError -> 0
  end

  def get_tenant_connection_count(nil), do: 0

  @doc """
  Reset connection count for a tenant. Use for testing or maintenance.
  """
  @spec reset_tenant_connection_count(String.t()) :: :ok
  def reset_tenant_connection_count(tenant_id) when is_binary(tenant_id) do
    if tenant_table_exists?() do
      :ets.delete(@tenant_connections_table, tenant_id)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def reset_tenant_connection_count(nil), do: :ok

  @doc """
  Get connection stats for a specific tenant.
  """
  @spec tenant_connection_stats(String.t()) :: map()
  def tenant_connection_stats(tenant_id) when is_binary(tenant_id) do
    current = get_tenant_connection_count(tenant_id)
    max_connections = get_tenant_max_connections(tenant_id)

    %{
      tenant_id: tenant_id,
      current_connections: current,
      max_connections: max_connections,
      quota_unlimited: is_nil(max_connections) or max_connections == 0
    }
  end

  # Server Implementation

  @impl true
  def init(opts) do
    max_pending = Keyword.get(opts, :max_pending_handshakes, get_config(:max_pending_handshakes))
    max_total = Keyword.get(opts, :max_total_connections, get_config(:max_total_connections))

    # Create ETS table for tenant connection counts
    # :public for access from any process (connection handlers call directly)
    # :set for unique keys, counter_write for atomic increments
    :ets.new(@tenant_connections_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    # Create ETS table for tracking PIDs that have claimed tenant slots
    # Key: {tenant_id, pid}, Value: monitor_ref
    # This allows automatic cleanup when a process dies
    :ets.new(@tenant_pid_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    # Reverse index: pid -> tenant_id (see attribute comment). Maintained in
    # register_tenant_pid/unregister_tenant_pid; @tenant_pid_table stays the
    # source of truth (the monitor ref lives there).
    :ets.new(@pid_tenant_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    # Create ETS table for per-IP connection counts (pre-auth flood protection)
    :ets.new(@ip_connection_counts_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    # Create ETS table for tracking PIDs that have claimed IP slots
    # Key: {ip_key, pid}, Value: monitor_ref
    :ets.new(@ip_pid_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    :ets.new(@pid_ip_table, [
      :named_table,
      :bag,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    # Per-site connection counts and their owners (reverse door), and the
    # unauthenticated connections per address.
    for table <- [
          @site_connections_table,
          @pid_site_table,
          @unauth_counts_table,
          @unauth_pid_table
        ] do
      :ets.new(table, [
        :named_table,
        :set,
        :public,
        {:write_concurrency, true},
        {:read_concurrency, true}
      ])
    end

    max_per_ip = get_config(:max_connections_per_ip)

    # Cache max_connections_per_ip in persistent_term for zero-cost reads.
    # request_admission_for_ip/2 is called directly from connection handlers
    # (not via GenServer), so GenServer state caching is not an option.
    put_max_connections_per_ip(max_per_ip)
    # Half the node's connections at most go to clients nobody has identified.
    :persistent_term.put({__MODULE__, :unauthenticated_budget}, div(max_total, 2))

    Logger.info(
      "[ConnectionAdmission] Started with max_pending_handshakes=#{max_pending}, " <>
        "max_total_connections=#{max_total}, max_connections_per_ip=#{max_per_ip}"
    )

    state = %{
      max_pending_handshakes: max_pending,
      max_total_connections: max_total,
      # token => {monitored_pid, monitor_ref}. The ref is kept so we can
      # demonitor on transfer/release — otherwise the monitor on the
      # long-lived AcceptWorker (the original caller) leaks forever.
      pending_handshakes: %{},
      # monitor_ref => token, so a DOWN finds its handshake without walking
      # every pending one (up to max_pending_handshakes of them, per DOWN).
      pending_refs: %{},
      # address => :gb_sets of {seq, token}: the tokens each address holds,
      # oldest first, for the fair-share reclaim.
      holders: %{},
      # :gb_sets of {count, address} over the same tokens, so the biggest
      # holder is :gb_sets.largest/1 (O(log n)) rather than a scan of every
      # address inside this GenServer while a flood keeps the pool full.
      by_count: :gb_sets.new(),
      next_seq: 0,
      total_admitted: 0,
      total_rejected: 0,
      total_released: 0,
      total_reclaimed: 0,
      tenant_quota_rejected: 0
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:request_admission, conn_meta, socket, deadline}, from, state) do
    if System.monotonic_time(:millisecond) >= deadline do
      Logger.warning(
        "[ConnectionAdmission] Admission request reached after its caller's deadline - " <>
          "not admitting#{conn_suffix(conn_meta)}"
      )

      {:reply, {:error, :overloaded}, %{state | total_rejected: state.total_rejected + 1}}
    else
      handle_call({:request_admission, conn_meta, socket}, from, state)
    end
  end

  def handle_call({:request_admission, conn_meta, socket}, {from_pid, _}, state) do
    current_pending = map_size(state.pending_handshakes)
    total_connections = ConnectionTracker.count()
    address = address_key(conn_meta)

    cond do
      # Check total connection limit
      total_connections >= state.max_total_connections ->
        emit_rejection_telemetry(:total_limit, total_connections, state.max_total_connections)

        Logger.warning(
          "[ConnectionAdmission] Rejecting: connection limit reached " <>
            "(#{total_connections}/#{state.max_total_connections})#{conn_suffix(conn_meta)}"
        )

        {:reply, {:error, :overloaded}, %{state | total_rejected: state.total_rejected + 1}}

      current_pending < state.max_pending_handshakes ->
        admit(state, from_pid, address, socket)

      # Pool full. Fair share under contention: a token is only scarce when
      # someone else wants one, so instead of refusing every newcomer while one
      # address holds the whole pool (silent connections each hold a token for
      # the full handshake timeout), take one back from the biggest holder.
      true ->
        case reclaim_for(state, address) do
          {:ok, state} ->
            admit(state, from_pid, address, socket)

          :none ->
            emit_rejection_telemetry(
              :handshake_limit,
              current_pending,
              state.max_pending_handshakes
            )

            Logger.warning(
              "[ConnectionAdmission] Rejecting: handshake limit reached " <>
                "(#{current_pending}/#{state.max_pending_handshakes})#{conn_suffix(conn_meta)}"
            )

            {:reply, {:error, :overloaded}, %{state | total_rejected: state.total_rejected + 1}}
        end
    end
  end

  # A synchronous release (complete_handshake/1): once it replies, the token is
  # gone and can no longer be reclaimed out from under the connection.
  @impl true
  def handle_call({:release_handshake, token}, _from, state) do
    {:reply, :ok, drop_token(state, token, :demonitor)}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    stats = %{
      pending_handshakes: map_size(state.pending_handshakes),
      max_pending_handshakes: state.max_pending_handshakes,
      max_total_connections: state.max_total_connections,
      total_admitted: state.total_admitted,
      total_rejected: state.total_rejected,
      total_released: state.total_released,
      total_reclaimed: state.total_reclaimed
    }

    {:reply, stats, state}
  end

  @impl true
  def handle_call({:monitor_tenant_pid, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, ref, state}
  end

  @impl true
  def handle_cast({:release_handshake, token}, state) do
    {:noreply, drop_token(state, token, :demonitor)}
  end

  @impl true
  def handle_cast({:transfer_to_handler, token, handler_pid}, state) do
    case Map.fetch(state.pending_handshakes, token) do
      {:ok, %{ref: old_ref} = entry} ->
        # Stop monitoring the original caller (the AcceptWorker) — it never
        # dies, so leaving that monitor in place leaks one ref per connection.
        # Monitor the handler instead so its DOWN auto-releases the token.
        Process.demonitor(old_ref, [:flush])
        new_ref = Process.monitor(handler_pid)
        entry = %{entry | pid: handler_pid, ref: new_ref}

        {:noreply,
         %{
           state
           | pending_handshakes: Map.put(state.pending_handshakes, token, entry),
             pending_refs: state.pending_refs |> Map.delete(old_ref) |> Map.put(new_ref, token)
         }}

      :error ->
        {:noreply, state}
    end
  end

  # The monitor of `register_ip_pid/2` and `register_tenant_pid/2`. The ref
  # is written only over the row's `:pending`: the claim may already be
  # released (its row gone), or released and claimed again, in which case the
  # row is this cast's successor's, and its own cast sets that one. Either
  # way this monitor is let go rather than overwrite or bring back a row.
  @impl true
  def handle_cast({:monitor_slot_pid, table, key, pid}, state) do
    ref = Process.monitor(pid)

    if :ets.select_replace(table, [{{key, :pending}, [], [{{{key}, ref}}]}]) == 0 do
      Process.demonitor(ref, [:flush])
    end

    {:noreply, state}
  rescue
    ArgumentError -> {:noreply, state}
  end

  # A slot's monitor belongs to THIS process, so only this process can remove
  # it: `Process.demonitor/2` called by anyone else returns true and does
  # nothing (verified on OTP 29). The release functions run in the connection
  # handler and used to call it there, so no monitor was ever removed — every
  # released slot still delivered its DOWN, and a pid that outlived its slot
  # (a keep-alive connection switching tenant) kept one more monitor per claim.
  @impl true
  def handle_cast({:demonitor, ref}, state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    # A monitor ref is one of four things: a pending handshake's, a tenant
    # slot's, an IP slot's or a site slot's. Each is an O(1) lookup by that
    # ref or by the pid; the monitor that fired is already gone, so no
    # demonitor is needed here.
    state =
      case Map.fetch(state.pending_refs, ref) do
        :error -> state
        {:ok, token} -> drop_token(state, token, :monitor_gone)
      end

    release_tenant_slot_by_monitor(ref, pid)
    release_ip_slot_by_monitor(ref, pid)
    release_site_slot_by_monitor(ref, pid)

    {:noreply, state}
  end

  # Private

  defp admit(state, from_pid, address, socket) do
    token = make_ref()
    # Monitor the caller to auto-release if it crashes. Keep the ref so
    # transfer_to_handler/release can demonitor it — otherwise this
    # monitor on the long-lived AcceptWorker leaks (one per connection).
    ref = Process.monitor(from_pid)
    seq = state.next_seq

    entry = %{pid: from_pid, ref: ref, address: address, seq: seq, socket: socket}

    emit_admission_telemetry(
      map_size(state.pending_handshakes) + 1,
      state.max_pending_handshakes
    )

    own = holder_count(state.holders, address)

    holders =
      Map.update(
        state.holders,
        address,
        :gb_sets.singleton({seq, token}),
        &:gb_sets.add({seq, token}, &1)
      )

    {:reply, {:ok, token},
     %{
       state
       | pending_handshakes: Map.put(state.pending_handshakes, token, entry),
         pending_refs: Map.put(state.pending_refs, ref, token),
         holders: holders,
         by_count: recount(state.by_count, address, own, own + 1),
         next_seq: seq + 1,
         total_admitted: state.total_admitted + 1
     }}
  end

  # Fair share: the pool divided by the addresses holding tokens, counting the
  # requester. An address under its share takes the oldest pending connection
  # of the biggest holder; the biggest holder itself is never helped this way,
  # so a single address alone still gets the whole pool. Only tokens admitted
  # with a socket can be reclaimed — closing it is how the holder learns.
  defp reclaim_for(state, address) do
    own = holder_count(state.holders, address)
    holding = map_size(state.holders) + if(own == 0, do: 1, else: 0)
    fair_share = max(div(state.max_pending_handshakes, holding), 1)

    with true <- own < fair_share,
         {:ok, victim_address, victim_count, victim_token} when victim_address != address <-
           oldest_of_biggest(state),
         {:ok, %{socket: socket}} when socket != nil <-
           fetch_pending(state, victim_token) do
      _ = :gen_tcp.close(socket)

      Logger.warning(
        "[ConnectionAdmission] Handshake pool full: reclaimed the oldest pending " <>
          "connection of #{format_address(victim_address)} (holding #{victim_count}) " <>
          "for #{format_address(address)} (holding #{own}, fair share #{fair_share})"
      )

      :telemetry.execute(
        [:alternera, :connection_admission, :reclaimed],
        %{count: 1},
        %{from: victim_address, to: address, fair_share: fair_share}
      )

      state = drop_token(state, victim_token, :demonitor)
      {:ok, %{state | total_reclaimed: state.total_reclaimed + 1}}
    else
      _ -> :none
    end
  end

  defp oldest_of_biggest(state) do
    if :gb_sets.is_empty(state.by_count) do
      :empty
    else
      {count, address} = :gb_sets.largest(state.by_count)
      {_seq, token} = :gb_sets.smallest(Map.fetch!(state.holders, address))
      {:ok, address, count, token}
    end
  end

  # The indexes are kept in step by admit/4 and drop_token/3; a token missing
  # here is a bookkeeping bug, logged rather than allowed to crash admission.
  defp fetch_pending(state, token) do
    case Map.fetch(state.pending_handshakes, token) do
      {:ok, entry} ->
        {:ok, entry}

      :error ->
        Logger.error(
          "[ConnectionAdmission] Reclaim candidate #{inspect(token)} is in the holder " <>
            "index but not pending — not reclaiming"
        )

        :error
    end
  end

  defp recount(by_count, address, old, new) do
    by_count = if old > 0, do: :gb_sets.delete_any({old, address}, by_count), else: by_count
    if new > 0, do: :gb_sets.add({new, address}, by_count), else: by_count
  end

  # Removes a pending token from every index. `:monitor_gone` is the DOWN path,
  # where the monitor has already fired and must not be demonitored.
  defp drop_token(state, token, monitor) do
    case Map.pop(state.pending_handshakes, token) do
      {nil, _pending} ->
        state

      {%{ref: ref, address: address, seq: seq}, pending} ->
        if monitor == :demonitor, do: Process.demonitor(ref, [:flush])

        own = holder_count(state.holders, address)
        holders = remove_holder(state.holders, address, {seq, token})

        %{
          state
          | pending_handshakes: pending,
            pending_refs: Map.delete(state.pending_refs, ref),
            holders: holders,
            by_count: recount(state.by_count, address, own, holder_count(holders, address)),
            total_released: state.total_released + 1
        }
    end
  end

  defp remove_holder(holders, address, key) do
    case Map.fetch(holders, address) do
      {:ok, tokens} ->
        tokens = :gb_sets.delete_any(key, tokens)

        if :gb_sets.is_empty(tokens),
          do: Map.delete(holders, address),
          else: Map.put(holders, address, tokens)

      :error ->
        holders
    end
  end

  defp holder_count(holders, address) do
    case Map.fetch(holders, address) do
      {:ok, tokens} -> :gb_sets.size(tokens)
      :error -> 0
    end
  end

  # Callers without a client address (request_admission/0) share one key.
  defp address_key(client_ip) when is_binary(client_ip) and client_ip != "", do: client_ip
  defp address_key(_), do: :unknown

  defp format_address(:unknown), do: "an unknown address"
  defp format_address(address), do: address

  # Render connection metadata (currently the client IP) as a log suffix.
  # Returns "" when no metadata was supplied so callers that don't have a
  # socket handy keep their original log format.
  defp conn_suffix(nil), do: ""
  defp conn_suffix(""), do: ""
  defp conn_suffix(client_ip) when is_binary(client_ip), do: " client=#{client_ip}"

  # Precedence: :proxy (env var overrides) -> :proxy_defaults (config.exs).
  # These values are read once at init/1 and cached in GenServer state,
  # so changes via env vars require an application restart to take effect.
  defp get_config(key) do
    case key do
      :max_pending_handshakes -> Defaults.max_pending_handshakes()
      :max_total_connections -> Defaults.max_total_connections()
      :max_connections_per_ip -> Defaults.max_connections_per_ip()
    end
  end

  defp emit_rejection_telemetry(reason, current, limit) do
    :telemetry.execute(
      [:alternera, :connection_admission, :rejected],
      %{count: 1},
      %{reason: reason, current: current, limit: limit}
    )
  end

  defp emit_admission_telemetry(current, max) do
    :telemetry.execute(
      [:alternera, :connection_admission, :admitted],
      %{count: 1, pending: current},
      %{max_pending: max}
    )
  end

  defp emit_tenant_rejection_telemetry(tenant_id, current, limit) do
    :telemetry.execute(
      [:alternera, :connection_admission, :tenant_quota_exceeded],
      %{count: 1},
      %{tenant_id: tenant_id, current: current, limit: limit}
    )
  end

  # Check if tenant connections ETS table exists
  defp tenant_table_exists? do
    :ets.whereis(@tenant_connections_table) != :undefined
  rescue
    _ -> false
  end

  # Get tenant's max connections setting from cache
  defp get_tenant_max_connections(tenant_id) do
    case Settings.get_tenant_setting(tenant_id, :max_concurrent_connections) do
      {:ok, value} -> value
      {:error, :not_found} -> nil
    end
  end

  # Atomically increment tenant connection count
  defp increment_tenant_count(tenant_id) do
    if tenant_table_exists?() do
      :ets.update_counter(@tenant_connections_table, tenant_id, {2, 1}, {tenant_id, 0})
    end
  rescue
    ArgumentError -> :ok
  end

  # Atomically decrement tenant connection count (minimum 0)
  defp decrement_tenant_count(tenant_id) do
    if tenant_table_exists?() do
      # Use update_counter with a threshold to prevent going below 0
      try do
        :ets.update_counter(@tenant_connections_table, tenant_id, {2, -1, 0, 0})
      rescue
        ArgumentError ->
          # Key doesn't exist, nothing to decrement
          :ok
      end
    end
  rescue
    ArgumentError -> :ok
  end

  # Register a PID as having claimed a tenant slot; its monitor releases the
  # slot when the process dies. Same shape as `register_ip_pid/2`, for the
  # same reason: a monitor taken by a call before the rows were written left
  # the slot counted and unreleasable whenever that call timed out, and the
  # tenant drifted towards its quota.
  defp register_tenant_pid(tenant_id, pid) do
    if tenant_pid_table_exists?() and
         :ets.insert_new(@tenant_pid_table, {{tenant_id, pid}, :pending}) do
      :ets.insert(@pid_tenant_table, {pid, tenant_id})
      GenServer.cast(__MODULE__, {:monitor_slot_pid, @tenant_pid_table, {tenant_id, pid}, pid})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Unregister a PID from having a tenant slot
  # Returns true if it was registered, false otherwise
  defp unregister_tenant_pid(tenant_id, pid) do
    if tenant_pid_table_exists?() do
      case :ets.lookup(@tenant_pid_table, {tenant_id, pid}) do
        [{{^tenant_id, ^pid}, ref}] ->
          :ets.delete(@tenant_pid_table, {tenant_id, pid})
          delete_pid_index(tenant_id, pid)
          demonitor(ref)
          true

        [] ->
          false
      end
    else
      false
    end
  rescue
    _ -> false
  end

  # True if this pid already holds a slot for this tenant (keep-alive reuse).
  defp pid_holds_tenant_slot?(tenant_id, pid) do
    if tenant_pid_table_exists?() do
      :ets.lookup(@tenant_pid_table, {tenant_id, pid}) != []
    else
      false
    end
  rescue
    _ -> false
  end

  # Release the slot for any *other* tenant this pid holds (the keep-alive
  # tenant-switch case), keeping `keep_tenant_id`.
  defp release_other_tenant_slots(keep_tenant_id, pid) do
    release_pid_tenant_slots(pid, keep_tenant_id)
  end

  # Release the tenant slot held by `pid`, unless it is for `except` (nil =
  # release regardless). O(1) via the pid -> tenant reverse index — this runs
  # on every connection open (first claim) and close, so a full-table
  # :ets.match scan here would be a scalability hazard under churn.
  defp release_pid_tenant_slots(pid, except) do
    if tenant_pid_table_exists?() do
      case :ets.lookup(@pid_tenant_table, pid) do
        [{^pid, tenant_id}] when tenant_id != except ->
          if unregister_tenant_pid(tenant_id, pid) do
            decrement_tenant_count(tenant_id)
          end

        _ ->
          :ok
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  # Delete the reverse-index entry, but only if it still points at this
  # tenant — a racing claim for another tenant may already have overwritten it.
  defp delete_pid_index(tenant_id, pid) do
    :ets.select_delete(@pid_tenant_table, [{{pid, tenant_id}, [], [true]}])
  rescue
    _ -> :ok
  end

  # Release tenant slot when a monitored process dies
  defp release_tenant_slot_by_monitor(ref, pid) do
    if tenant_pid_table_exists?() do
      # Find and remove entries for this pid
      # The ETS table stores {{tenant_id, pid}, monitor_ref}
      # O(1) via the reverse index; verify the monitor ref against the source
      # of truth so a stale DOWN (slot already re-claimed) can't double-release.
      with [{^pid, tenant_id}] <- :ets.lookup(@pid_tenant_table, pid),
           [{{^tenant_id, ^pid}, ^ref}] <- :ets.lookup(@tenant_pid_table, {tenant_id, pid}) do
        :ets.delete(@tenant_pid_table, {tenant_id, pid})
        delete_pid_index(tenant_id, pid)
        decrement_tenant_count(tenant_id)

        Logger.debug(
          "[ConnectionAdmission] Auto-released tenant slot for #{String.slice(tenant_id, 0, 8)}... (process died)"
        )
      else
        _ -> :ok
      end
    end
  rescue
    _ -> :ok
  end

  # Check if tenant PID table exists
  defp tenant_pid_table_exists? do
    :ets.whereis(@tenant_pid_table) != :undefined
  rescue
    _ -> false
  end

  # IP connection tracking helpers

  # Normalize IP to string for consistent keys
  defp normalize_ip(ip) when is_tuple(ip) do
    ip |> Tuple.to_list() |> Enum.join(".")
  end

  defp normalize_ip(ip) when is_binary(ip), do: ip

  # Check if IP connections ETS table exists
  defp ip_table_exists? do
    :ets.whereis(@ip_connection_counts_table) != :undefined
  rescue
    _ -> false
  end

  # Check if IP PID table exists
  defp ip_pid_table_exists? do
    :ets.whereis(@ip_pid_table) != :undefined
  rescue
    _ -> false
  end

  # Atomically increment IP connection count
  defp increment_ip_count(ip_key) do
    if ip_table_exists?() do
      :ets.update_counter(@ip_connection_counts_table, ip_key, {2, 1}, {ip_key, 0})
    end
  rescue
    ArgumentError -> :ok
  end

  # Atomically decrement IP connection count (minimum 0)
  defp decrement_ip_count(ip_key) do
    if ip_table_exists?() do
      try do
        :ets.update_counter(@ip_connection_counts_table, ip_key, {2, -1, 0, 0})
      rescue
        ArgumentError -> :ok
      end
    end
  rescue
    ArgumentError -> :ok
  end

  # Register a PID as having claimed an IP slot
  # The rows go in at once, so `release_ip_slot/2` always finds the claim it
  # has to give back; the monitor follows by cast and fills in the ref. The
  # monitor used to come from a call made before the rows were written: when
  # that call timed out under load the rows were skipped, and the count,
  # already incremented, was never given back by either release path.
  defp register_ip_pid(ip_key, pid) do
    if ip_pid_table_exists?() and :ets.insert_new(@ip_pid_table, {{ip_key, pid}, :pending}) do
      :ets.insert(@pid_ip_table, {pid, ip_key})
      GenServer.cast(__MODULE__, {:monitor_slot_pid, @ip_pid_table, {ip_key, pid}, pid})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Unregister a PID from having an IP slot
  defp unregister_ip_pid(ip_key, pid) do
    if ip_pid_table_exists?() do
      case :ets.lookup(@ip_pid_table, {ip_key, pid}) do
        [{{^ip_key, ^pid}, ref}] ->
          :ets.delete(@ip_pid_table, {ip_key, pid})
          :ets.delete_object(@pid_ip_table, {pid, ip_key})
          demonitor(ref)
          true

        [] ->
          false
      end
    else
      false
    end
  rescue
    _ -> false
  end

  # Release IP slot when a monitored process dies
  defp release_ip_slot_by_monitor(ref, pid) do
    if ip_pid_table_exists?() do
      # Via the reverse index; the ref is checked against the source of truth
      # so a stale DOWN (slot already re-claimed) cannot double-release.
      for {^pid, ip_key} <- :ets.lookup(@pid_ip_table, pid),
          [{{^ip_key, ^pid}, ^ref}] <- [:ets.lookup(@ip_pid_table, {ip_key, pid})] do
        :ets.delete(@ip_pid_table, {ip_key, pid})
        :ets.delete_object(@pid_ip_table, {pid, ip_key})
        decrement_ip_count(ip_key)

        Logger.debug("[ConnectionAdmission] Auto-released IP slot for #{ip_key} (process died)")
      end
    end

    # A connection that ended before it authenticated.
    mark_authenticated(pid)
  rescue
    _ -> :ok
  end

  # See handle_cast({:demonitor, _}): the monitor is this GenServer's. An IP
  # claim released before its monitor was set has none to remove.
  defp demonitor(ref) when is_reference(ref), do: GenServer.cast(__MODULE__, {:demonitor, ref})
  defp demonitor(:pending), do: :ok

  defp unauthenticated_budget do
    :persistent_term.get(
      {__MODULE__, :unauthenticated_budget},
      div(get_config(:max_total_connections), 2)
    )
  end

  defp unauthenticated_count(key) do
    case :ets.lookup(@unauth_counts_table, key) do
      [{^key, count}] -> count
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  # Every connection starts here: nothing is known about its client until a
  # request head, a certificate or a registered address says who it is.
  defp note_unauthenticated(ip_key, pid) do
    if :ets.insert_new(@unauth_pid_table, {pid, ip_key}) do
      :ets.update_counter(@unauth_counts_table, ip_key, {2, 1}, {ip_key, 0})
      :ets.update_counter(@unauth_counts_table, :total, {2, 1}, {:total, 0})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp drop_unauthenticated(ip_key) do
    :ets.update_counter(@unauth_counts_table, ip_key, {2, -1, 0, 0})
    # An address with nothing left is no longer one of those sharing the budget.
    :ets.select_delete(@unauth_counts_table, [{{ip_key, 0}, [], [true]}])
    :ets.update_counter(@unauth_counts_table, :total, {2, -1, 0, 0}, {:total, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Below the budget nothing is held back but by the per-address limit, so a
  # burst from one address needs no tuning. At the budget, an address gets a
  # new connection only while it holds less than its share: the budget
  # divided by the addresses that hold unauthenticated connections, itself
  # included. An address alone has the whole budget; five addresses that
  # filled it are each held to a fifth while a sixth is let in. Nothing is
  # taken back from an address over its share: its connections end at the
  # request-head deadline, and it reconnects under the smaller share.
  #
  # An address a client is registered for is not held back: its
  # connections are identified by the address alone, a moment later.
  defp unauthenticated_share_exceeded?(ip_key, budget) do
    if unauthenticated_count(:total) < budget do
      false
    else
      own = unauthenticated_count(ip_key)
      sharing = max(:ets.info(@unauth_counts_table, :size) - 1, 0)
      addresses = max(if(own == 0, do: sharing + 1, else: sharing), 1)

      own >= max(div(budget, addresses), 1) and not address_registered?(ip_key)
    end
  rescue
    ArgumentError -> false
  end

  defp address_registered?(ip_key) do
    match?({:ok, _user_id, _auth_info}, Authenticator.authenticate(%{}, ip_key))
  rescue
    error ->
      Logger.warning(
        "[ConnectionAdmission] Could not look up address #{ip_key} for the " <>
          "unauthenticated budget, treating it as unregistered: #{Exception.message(error)}"
      )

      false
  end

  defp site_tables_exist? do
    :ets.whereis(@site_connections_table) != :undefined and
      :ets.whereis(@pid_site_table) != :undefined
  end

  # Floors at 0, like the tenant counter.
  defp decrement_site_count(site_id) do
    :ets.update_counter(@site_connections_table, site_id, {2, -1, 0, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The slot is counted already; it needs an owner whose exit gives it back.
  # Without a monitor it would never be released, so a failed call takes the
  # count back and lets the connection through uncounted.
  defp register_site_pid(site_id, pid) do
    ref = GenServer.call(__MODULE__, {:monitor_tenant_pid, pid}, 5000)
    :ets.insert(@pid_site_table, {pid, site_id, ref})
    :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[ConnectionAdmission] Could not monitor a connection of site #{site_id}, " <>
          "leaving it uncounted: #{inspect(reason)}"
      )

      decrement_site_count(site_id)
      :ok
  end

  # The ref is matched against the stored one so a stale DOWN (the pid's
  # tenant or IP monitor) does not release the site slot twice.
  defp release_site_slot_by_monitor(ref, pid) do
    case :ets.lookup(@pid_site_table, pid) do
      [{^pid, site_id, ^ref}] ->
        :ets.delete(@pid_site_table, pid)
        decrement_site_count(site_id)

      _ ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp emit_ip_rejection_telemetry(ip_key, current, limit) do
    :telemetry.execute(
      [:alternera, :connection_admission, :ip_limit_exceeded],
      %{count: 1},
      %{ip: ip_key, current: current, limit: limit}
    )
  end
end
