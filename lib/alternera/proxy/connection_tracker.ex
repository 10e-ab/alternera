defmodule Alternera.Proxy.ConnectionTracker do
  @moduledoc """
  Tracks active proxy connections with last activity timestamps and connection types.

  ETS table structure: `{conn_id, pid, last_activity, conn_type, shutdown_target}`

  Connection types:
  - `:pending` - Initial state before protocol detection
  - `:http` - Plain HTTP connection
  - `:https` - HTTPS/TLS connection
  - `:http2` - HTTP/2 connection
  - `:websocket` - WebSocket connection

  `shutdown_target` describes how to gracefully terminate the connection during
  proxy shutdown. It is one of:

  - `nil` — no protocol-aware shutdown registered yet (pending connection)
  - `{:websocket, loop_pid}` — WebSocket relay loop pid; receives a `:graceful_shutdown`
    message that triggers a Close(1001) frame
  - `{:sync_socket, socket, :gen_tcp | :ssl}` — HTTP/1.1 or HTTPS socket owned by a
    handler sitting in blocking recv. During graceful shutdown these sockets are
    NOT closed immediately; mid-request handlers are given a grace window to
    finish via the `HttpProxyServer` shutdown flag, and only *after* the soft
    drain window elapses do we nudge survivor sockets with `shutdown(:read_write)`
    to unblock idle recv calls.

  ## Tenant tags

  A connection learns its tenant only once identity is established, so the
  tenant lives in a companion table, `{conn_id, pid, tenant_id}`, written by
  `set_tenant/2` at each door's identity point and deleted wherever the
  connection's row is. It exists for `close_tenant/2`: disabling a tenant
  refuses new identities at the auth caches, and this is what reaches the
  connections that already have one.

  ## Site tags

  A reverse connection is pinned to one site for its life. The site lives in
  a second companion table of the same shape, `{conn_id, pid, {site_id,
  policy}}`, written by `set_site/3` where the reverse ingress admits the
  connection. `policy` is the site's `security_policy` (a hash of its sign-in
  and client-certificate settings, `Proxy.SiteCache`) as the connection
  resolved it. It exists for `close_sites_not_in/2`: a site that is disabled
  or deleted drops out of the vhost table, which refuses new connections,
  and a site whose sign-in settings changed has a new policy; this is what
  reaches the connections already pinned to the old one.

  ## Client tags

  A connection whose client was resolved once and is not asked again is
  tagged with it in a third companion table, `{conn_id, pid, client_id}`
  (`set_client/2`, `tag_current_client/1`): a forward connection, whose
  streaming forwarder, HTTP/2 codec or CONNECT tunnel carries the identity
  it started with, and a WebSocket session at either door, which signed in
  at its handshake. A plain request at a reverse site signs in each time
  and needs no tag. The table exists for `close_client_connections/2`: a
  change to a client or to one of its credentials drops its cached
  sign-ins, and this is what reaches the connections that signed in before
  the change. `close_gone_clients/0` reads the table too, for the clients
  that another node removed.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.Settings.Defaults
  alias Alternera.SettingsCache
  alias Alternera.SystemActor

  @table :proxy_connections
  @tenant_table :proxy_connection_tenants
  @site_table :proxy_connection_sites
  @client_table :proxy_connection_clients
  @tag_tables [@tenant_table, @site_table, @client_table]
  # How long `close_tenant/2` lets an HTTP/2 GOAWAY or a WebSocket
  # Close(1001) drain before the connection is killed outright.
  @tenant_close_grace_ms 5_000
  defp idle_timeout_seconds,
    do: Defaults.monitoring(:connection_idle_timeout_s, 300)

  @type conn_type :: :pending | :http | :https | :http2 | :websocket
  @type shutdown_target ::
          nil
          | {:http2, pid()}
          | {:websocket, pid()}
          | {:sync_socket, term(), :gen_tcp | :ssl}

  @doc """
  Creates the ETS table for connection tracking. Idempotent — safe to call
  multiple times (e.g. when an ephemeral second `HttpProxyServer` instance is
  started in tests alongside the primary one).

  Note: the existence check and `:ets.new` are not atomic, so two genuinely
  concurrent callers could both pass the guard. In practice this is safe
  because `init_table` is only called from `HttpProxyServer.init/1`, which
  runs inside a single GenServer init callback.
  """
  @spec init_table() :: :ok
  def init_table do
    if :ets.info(@table, :name) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, {:write_concurrency, true}])
    end

    for table <- @tag_tables, :ets.info(table, :name) == :undefined do
      :ets.new(table, [:named_table, :public, :set, {:write_concurrency, true}])
    end

    :ok
  end

  @doc """
  Registers a new connection with :pending type.
  """
  @spec register(term(), pid()) :: true
  def register(conn_id, pid) do
    if table_exists?() do
      :ets.insert(@table, {conn_id, pid, :os.system_time(:second), :pending, nil})
    else
      true
    end
  end

  @doc """
  Updates the connection type after protocol detection.
  Also refreshes the last activity timestamp.
  """
  @spec set_type(term(), conn_type()) :: true
  def set_type(conn_id, conn_type) do
    if table_exists?() do
      now = :os.system_time(:second)

      case :ets.lookup(@table, conn_id) do
        [{^conn_id, pid, _last_activity, _old_type, target}] ->
          :ets.insert(@table, {conn_id, pid, now, conn_type, target})

        [] ->
          # Connection already cleaned up, ignore
          true
      end
    else
      true
    end
  end

  @doc """
  Registers the protocol-specific shutdown target for a connection.

  Called by handlers after they've established their protocol state, so the
  shutdown coordinator knows how to gracefully terminate them. See the moduledoc
  for the shape of `shutdown_target`.
  """
  @spec set_shutdown_target(term(), shutdown_target()) :: true
  def set_shutdown_target(conn_id, target) do
    if table_exists?() do
      case :ets.lookup(@table, conn_id) do
        [{^conn_id, pid, last_activity, conn_type, _old_target}] ->
          :ets.insert(@table, {conn_id, pid, last_activity, conn_type, target})

        [] ->
          # Connection already cleaned up, ignore
          true
      end
    else
      true
    end
  end

  @doc """
  Sets the connection's type and its shutdown target in ONE write.

  `set_type/2` followed by `set_shutdown_target/2` leaves the row readable, for
  the moment between them, as a negotiated protocol with a `nil` target — and
  `shutdown_all/1` takes its `:ets.tab2list/1` snapshot from another process at
  any moment. Such a row matches no target-shaped `dispatch_signal/4` clause
  and no longer matches the `:pending` one, so it lands in the force-kill
  catch-all: the connection is killed outright in phase 1 instead of being
  drained, which is the failure this pairing exists to prevent. Handlers that
  know both values at once must use this rather than the two setters.

  Also refreshes the last activity timestamp, like `set_type/2`.
  """
  @spec set_type_and_target(term(), conn_type(), shutdown_target()) :: true
  def set_type_and_target(conn_id, conn_type, target) do
    if table_exists?() do
      case :ets.lookup(@table, conn_id) do
        [{^conn_id, pid, _last_activity, _old_type, _old_target}] ->
          :ets.insert(@table, {conn_id, pid, :os.system_time(:second), conn_type, target})

        [] ->
          # Connection already cleaned up, ignore
          true
      end
    else
      true
    end
  end

  @doc """
  Updates the last activity timestamp for a connection.
  Call this on any request/response/frame activity — cheap enough for
  per-frame call sites: timestamps have second granularity, so the write is
  skipped when the entry is already stamped with the current second (at most
  one ETS insert per connection per second).
  """
  @spec touch(term()) :: true
  def touch(conn_id) do
    if table_exists?() do
      now = :os.system_time(:second)

      case :ets.lookup(@table, conn_id) do
        [{^conn_id, _pid, last_activity, _conn_type, _target}] when last_activity >= now ->
          true

        [{^conn_id, pid, _last_activity, conn_type, target}] ->
          :ets.insert(@table, {conn_id, pid, now, conn_type, target})

        [] ->
          # Connection already cleaned up, ignore
          true
      end
    else
      true
    end
  end

  @doc """
  Tags a connection with the tenant its identity resolved to. Called at each
  door's identity point; a keep-alive connection that re-authenticates as
  another tenant is re-tagged. A `nil` tenant, an unknown connection or a
  missing table is a no-op.
  """
  @spec set_tenant(term(), String.t() | nil) :: true
  def set_tenant(_conn_id, nil), do: true

  def set_tenant(conn_id, tenant_id) when is_binary(tenant_id) do
    cond do
      not tenant_table_exists?() ->
        true

      # Keep-alive connections re-tag on every request; skip the write when
      # nothing changed.
      tenant_of(conn_id) == tenant_id ->
        true

      true ->
        case :ets.lookup(@table, conn_id) do
          [{^conn_id, pid, _last_activity, _conn_type, _target}] ->
            # The connection has an identity from here on: it no longer
            # counts against the node's budget of unauthenticated ones.
            ConnectionAdmission.mark_authenticated(pid)
            :ets.insert(@tenant_table, {conn_id, pid, tenant_id})

          [] ->
            Logger.debug(
              "[ConnectionTracker] no row for #{inspect(conn_id)}; tenant #{tenant_id} " <>
                "not tagged, so disabling it will not close this connection"
            )

            true
        end
    end
  end

  @doc """
  `set_tenant/2` for the calling handler, whose connection id every door
  stamps into Logger metadata as `:con_id`.
  """
  @spec tag_current_tenant(String.t() | nil) :: true
  def tag_current_tenant(tenant_id) do
    case Logger.metadata()[:con_id] do
      # Every door stamps :con_id before identity resolves, so reaching this
      # means a door that skipped it: a code bug that defeats the kill switch.
      nil when is_binary(tenant_id) ->
        Logger.warning(
          "[ConnectionTracker] no con_id in Logger metadata; tenant #{tenant_id} " <>
            "not tagged, so disabling it will not close this connection"
        )

        true

      nil ->
        true

      conn_id ->
        set_tenant(conn_id, tenant_id)
    end
  end

  @doc "The tenant a connection is tagged with, or `nil`."
  @spec tenant_of(term()) :: String.t() | nil
  def tenant_of(conn_id) do
    if tenant_table_exists?() do
      case :ets.lookup(@tenant_table, conn_id) do
        [{^conn_id, _pid, tenant_id}] -> tenant_id
        [] -> nil
      end
    end
  end

  @doc """
  Unregisters a connection when it closes.
  """
  @spec unregister(term()) :: true
  def unregister(conn_id) do
    if table_exists?() do
      delete_tags(conn_id)
      :ets.delete(@table, conn_id)
    else
      true
    end
  end

  @doc """
  Cleans up connections associated with a dead process.
  """
  @spec cleanup_by_pid(pid()) :: true
  def cleanup_by_pid(pid) do
    if table_exists?() do
      for table <- @tag_tables, tag_table_exists?(table) do
        :ets.match_delete(table, {:_, pid, :_})
      end

      :ets.match_delete(@table, {:_, pid, :_, :_, :_})
    else
      true
    end
  end

  @doc """
  Closes every connection on this node tagged with `tenant_id`.

  Each connection gets the signal `shutdown_all/1` gives it — GOAWAY for
  HTTP/2, Close(1001) for a WebSocket — except HTTP/1.1, whose socket is shut
  down at once: there is no next-request check to stop a keep-alive
  connection, so a disabled tenant would otherwise keep being served. That
  also cuts a response in flight, which is what a kill switch is for. A
  connection with no drain target (a passthrough tunnel, a connection still
  `:pending`) is killed outright. Whatever is still alive after `grace_ms` is
  killed, because the H2 codec may have long streams left to drain.

  Node-local: other nodes reach their own connections through
  `close_disabled_tenants/0`. Returns the number of connections signalled.
  """
  @spec close_tenant(String.t(), non_neg_integer()) :: non_neg_integer()
  def close_tenant(tenant_id, grace_ms \\ @tenant_close_grace_ms) when is_binary(tenant_id) do
    rows = tagged_rows(@tenant_table, tenant_id)

    if rows != [] do
      Logger.warning(
        "[ConnectionTracker] tenant #{tenant_id} is disabled — closing " <>
          "#{length(rows)} established connection(s)"
      )

      close_rows(rows, grace_ms)
    end

    length(rows)
  end

  @doc """
  Tags a connection with the reverse site it is pinned to and the site's
  security policy as the connection resolved it. Called where the reverse
  ingress admits the connection. A `nil` site, an unknown connection or a
  missing table is a no-op.
  """
  @spec set_site(term(), String.t() | nil, term()) :: true
  def set_site(conn_id, site_id, policy \\ nil)

  def set_site(_conn_id, nil, _policy), do: true

  def set_site(conn_id, site_id, policy) when is_binary(site_id) do
    if tag_table_exists?(@site_table) do
      case :ets.lookup(@table, conn_id) do
        [{^conn_id, pid, _last_activity, _conn_type, _target}] ->
          :ets.insert(@site_table, {conn_id, pid, {site_id, policy}})

        [] ->
          Logger.debug(
            "[ConnectionTracker] no row for #{inspect(conn_id)}; site #{site_id} not " <>
              "tagged, so disabling or deleting it will not close this connection"
          )

          true
      end
    else
      true
    end
  end

  @doc """
  `set_site/2` for the calling handler, whose connection id every door
  stamps into Logger metadata as `:con_id`.
  """
  @spec tag_current_site(String.t() | nil, term()) :: true
  def tag_current_site(site_id, policy \\ nil) do
    case Logger.metadata()[:con_id] do
      nil when is_binary(site_id) ->
        Logger.warning(
          "[ConnectionTracker] no con_id in Logger metadata; site #{site_id} not " <>
            "tagged, so disabling or deleting it will not close this connection"
        )

        true

      nil ->
        true

      conn_id ->
        set_site(conn_id, site_id, policy)
    end
  end

  @doc "The reverse site a connection is tagged with, or `nil`."
  @spec site_of(term()) :: String.t() | nil
  def site_of(conn_id) do
    if tag_table_exists?(@site_table) do
      case :ets.lookup(@site_table, conn_id) do
        [{^conn_id, _pid, {site_id, _policy}}] -> site_id
        [] -> nil
      end
    end
  end

  @doc """
  Closes every connection on this node whose site tag is not in
  `served_sites`, with the signals `close_tenant/2` gives: GOAWAY for
  HTTP/2, Close(1001) for a WebSocket, the socket shut down at once for
  HTTP/1.1, and a kill for whatever is still alive after `grace_ms`.

  An entry of `served_sites` is a site id, which keeps every connection of
  that site, or `{site_id, policy}`, which keeps only the connections that
  were admitted under that security policy: a site whose sign-in or
  client-certificate settings were tightened would otherwise go on serving
  a connection admitted under the old ones for as long as it stays busy.

  `Proxy.SiteCache` calls it with the sites of the vhost table each
  time it has reloaded that table, on the node where a site was written and,
  through the periodic reload, on every other. A site leaves the table when
  it is disabled or deleted, when its tenant's reverse switch or the tenant
  itself is turned off, and when the installation flag or the licence is.
  A connection with no site tag, which is every forward-door connection, is
  never touched. Returns the number of connections signalled.
  """
  @spec close_sites_not_in(Enumerable.t(), non_neg_integer()) :: non_neg_integer()
  def close_sites_not_in(served_sites, grace_ms \\ @tenant_close_grace_ms) do
    if tag_table_exists?(@site_table) do
      served =
        Map.new(served_sites, fn
          {site_id, policy} -> {site_id, {:policy, policy}}
          site_id -> {site_id, :any}
        end)

      rows =
        @site_table
        |> :ets.select([{{:_, :_, :"$1"}, [], [:"$1"]}])
        |> Enum.uniq()
        |> Enum.flat_map(fn {site_id, policy} = tag ->
          why =
            case Map.fetch(served, site_id) do
              :error -> "is no longer served"
              {:ok, :any} -> nil
              {:ok, {:policy, ^policy}} -> nil
              {:ok, {:policy, _other}} -> "changed its sign-in or client-certificate settings"
            end

          rows = if why, do: tagged_rows(@site_table, tag), else: []

          if rows != [] do
            Logger.warning(
              "[ConnectionTracker] reverse site #{site_id} #{why} — " <>
                "closing #{length(rows)} established connection(s)"
            )
          end

          rows
        end)

      if rows != [], do: close_rows(rows, grace_ms)
      length(rows)
    else
      0
    end
  end

  @doc """
  Tags a connection with the client it serves without asking again. A
  `nil` client (nobody signed in), a `nil` or unknown connection, or a
  missing table is a no-op.
  """
  @spec set_client(term(), String.t() | nil) :: true
  def set_client(_conn_id, nil), do: true
  def set_client(nil, _client_id), do: true

  def set_client(conn_id, client_id) when is_binary(client_id) do
    cond do
      # A node that runs no forward listener tracks no connections.
      not tag_table_exists?(@client_table) ->
        true

      # A keep-alive connection is tagged again for every request.
      match?([{_, _, ^client_id}], :ets.lookup(@client_table, conn_id)) ->
        true

      true ->
        case :ets.lookup(@table, conn_id) do
          [{^conn_id, pid, _last_activity, _conn_type, _target}] ->
            :ets.insert(@client_table, {conn_id, pid, client_id})

          [] ->
            Logger.debug(
              "[ConnectionTracker] no row for #{inspect(conn_id)}; client #{client_id} " <>
                "not tagged, so a change to it will not close this connection"
            )

            true
        end
    end
  end

  @doc """
  `set_client/2` for the calling handler, whose connection id every door
  stamps into Logger metadata as `:con_id`.
  """
  @spec tag_current_client(String.t() | nil) :: true
  def tag_current_client(client_id), do: set_client(Logger.metadata()[:con_id], client_id)

  @doc """
  Closes every connection on this node tagged with `client_id`
  (`set_client/2`), as `close_tenant/2` closes a tenant's. A connection
  whose client may still sign in is closed too: the caller knows that the
  client or one of its credentials changed, not which credential a
  connection signed in with, and a client that is still allowed in
  connects again.

  Node-local. Returns the number of connections signalled.
  """
  @spec close_client_connections(String.t(), non_neg_integer()) :: non_neg_integer()
  def close_client_connections(client_id, grace_ms \\ @tenant_close_grace_ms)
      when is_binary(client_id) do
    rows = tagged_rows(@client_table, client_id)

    if rows != [] do
      Logger.warning(
        "[ConnectionTracker] client #{client_id} or a credential of it changed — closing " <>
          "#{length(rows)} connection(s) that signed in before"
      )

      close_rows(rows, grace_ms)
    end

    length(rows)
  end

  defp close_rows(rows, grace_ms) do
    Enum.each(rows, &signal_close/1)
    kill_after_grace(Enum.map(rows, fn {_id, pid, _, _, _} -> pid end), grace_ms)
  end

  @doc """
  Closes the connections of every tagged tenant that `SettingsCache` reads as
  disabled. Runs from the forward listener's 30-second sweep, so a tenant
  disabled through another node — whose write hooks only reach that node —
  is closed here once this node's settings refresh sees the flag. The
  forward listener also owns the tracker tables, so a node running without
  it (`DISABLE_PROXY_SERVER=true`) tracks no connections and closes none.
  """
  @spec close_disabled_tenants() :: :ok
  def close_disabled_tenants do
    if tenant_table_exists?() do
      @tenant_table
      |> :ets.select([{{:_, :_, :"$1"}, [], [:"$1"]}])
      |> Enum.uniq()
      |> Enum.filter(&(Map.get(SettingsCache.get_settings(&1), :disabled) == true))
      |> Enum.each(&close_tenant/1)
    end

    :ok
  end

  @doc """
  Closes the connections of every tagged client that may no longer sign in:
  deleted, switched off, or of a disabled tenant. Runs from the forward
  listener's 30-second sweep, as `close_disabled_tenants/0` does and for the
  same reason: a change made through another node closes that node's
  connections, and reaches this one by a message it may have missed. A
  credential that changed while its client may still sign in is not found
  here.

  One database read, none when no connection is tagged; a read that fails is
  logged and closes nothing.
  """
  @spec close_gone_clients() :: :ok
  def close_gone_clients do
    with [_ | _] = tagged <- tagged_clients(),
         {:ok, active} <- active_clients(tagged) do
      Enum.each(tagged -- active, &close_client_connections/1)
    end

    :ok
  end

  defp tagged_clients do
    if tag_table_exists?(@client_table) do
      @client_table
      |> :ets.select([{{:_, :_, :"$1"}, [], [:"$1"]}])
      |> Enum.uniq()
      |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1)))
    else
      []
    end
  end

  defp active_clients(ids) do
    Client
    |> Ash.Query.filter(id in ^ids and active == true and tenant.disabled == false)
    |> Ash.Query.select([:id])
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, clients} -> {:ok, Enum.map(clients, & &1.id)}
      {:error, error} -> unread(inspect(error))
    end
  rescue
    # A database that does not answer can raise.
    error -> unread(Exception.message(error))
  end

  defp unread(why) do
    Logger.error(
      "[ConnectionTracker] which clients may still sign in could not be read, " <>
        "no connection is closed: #{why}"
    )

    :unread
  end

  # The connection rows whose tag in `tag_table` is `value`.
  defp tagged_rows(tag_table, value) do
    if tag_table_exists?(tag_table) do
      tag_table
      |> :ets.match({:"$1", :_, value})
      |> Enum.flat_map(fn [conn_id] ->
        case :ets.lookup(@table, conn_id) do
          [] ->
            # A tag that outlived its row: drop it rather than skip it forever.
            :ets.delete(tag_table, conn_id)
            []

          rows ->
            rows
        end
      end)
    else
      []
    end
  end

  defp signal_close({_id, _pid, _last, _type, {:http2, h2_pid}}),
    do: send(h2_pid, :graceful_shutdown)

  defp signal_close({_id, _pid, _last, _type, {:websocket, ws_pid}}),
    do: send(ws_pid, :graceful_shutdown)

  defp signal_close({_id, _pid, _last, _type, {:sync_socket, socket, socket_mod}}) do
    socket_mod.shutdown(socket, :read_write)
  catch
    _, _ -> :ok
  end

  defp signal_close({_id, pid, _last, _type, _target}), do: kill_and_forget(pid)

  # :kill, not :shutdown — the H2 codec traps exits (see force_kill_survivors/1).
  # A killed handler never reaches its `after` block, and only the forward
  # door's handlers are watched by ConnectionReaper, so the row and tag are
  # dropped here: left behind, the next sweep would find them and kill the
  # pid again, by then perhaps another process.
  defp kill_and_forget(pid) do
    Process.exit(pid, :kill)
    cleanup_by_pid(pid)
  end

  defp kill_after_grace(pids, grace_ms) do
    Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
      Process.sleep(grace_ms)
      # Only a pid that still owns a row: one that exited during the grace
      # lost its row, and its pid may since belong to another process.
      pids |> Enum.filter(&tracked_pid?/1) |> Enum.each(&kill_and_forget/1)
    end)
  catch
    :exit, reason ->
      Logger.error(
        "[ConnectionTracker] could not schedule the grace kill for #{length(pids)} " <>
          "connection(s), killing now: #{inspect(reason)}"
      )

      Enum.each(pids, &kill_and_forget/1)
  end

  defp tracked_pid?(pid),
    do: table_exists?() and :ets.match(@table, {:_, pid, :_, :_, :_}) != []

  defp delete_tags(conn_id) do
    for table <- @tag_tables, tag_table_exists?(table) do
      :ets.delete(table, conn_id)
    end

    :ok
  end

  defp tenant_table_exists?, do: tag_table_exists?(@tenant_table)

  defp tag_table_exists?(table), do: :ets.info(table, :size) != :undefined

  @doc """
  Returns the current connection count.
  """
  @spec count() :: non_neg_integer()
  def count do
    case :ets.info(@table, :size) do
      :undefined -> 0
      count -> count
    end
  end

  @doc """
  Returns a breakdown of tracked connections by `conn_type`.
  """
  @spec counts_by_type() :: %{conn_type() => non_neg_integer()}
  def counts_by_type do
    if table_exists?() do
      :ets.foldl(
        fn {_id, _pid, _last, conn_type, _target}, acc ->
          Map.update(acc, conn_type, 1, &(&1 + 1))
        end,
        %{},
        @table
      )
    else
      %{}
    end
  end

  @doc """
  Checks if the table exists.
  """
  @spec table_exists?() :: boolean()
  def table_exists? do
    :ets.info(@table, :size) != :undefined
  end

  @doc """
  Cleans up stale (idle) connections.
  Only kills connections that have been idle for longer than the timeout.
  """
  @spec cleanup_stale() :: :ok
  def cleanup_stale do
    if table_exists?() do
      now = :os.system_time(:second)
      stale_threshold = now - idle_timeout_seconds()

      # Select connections where last_activity < stale_threshold
      stale =
        :ets.select(@table, [
          {
            {:"$1", :"$2", :"$3", :"$4", :"$5"},
            [{:<, :"$3", stale_threshold}],
            [{{:"$1", :"$2", :"$4"}}]
          }
        ])

      Enum.each(stale, fn {conn_id, pid, conn_type} ->
        if Process.alive?(pid) do
          type_str = format_conn_type(conn_type)

          # Emit con_id as event metadata (not Logger.metadata/1 — this is a
          # long-lived shared process and per-process metadata would leak into
          # later unrelated logs) so this line renders with the same `con_id=`
          # field the formatter attaches to handler-process logs.
          Logger.warning(
            "Killing stale #{type_str} connection (idle for >#{idle_timeout_seconds()}s)",
            con_id: conn_id
          )

          Process.exit(pid, :timeout)
        end

        delete_tags(conn_id)
        :ets.delete(@table, conn_id)
      end)

      if stale != [] do
        Logger.info("Cleaned up #{length(stale)} stale connections")
      end

      :ok
    else
      Logger.debug("Connection tracking table not initialized")
      :ok
    end
  end

  @doc """
  Gets info about a specific connection.
  """
  @spec get_info(term()) ::
          {:ok,
           %{
             pid: pid(),
             last_activity: integer(),
             conn_type: conn_type(),
             shutdown_target: shutdown_target()
           }}
          | :not_found
  def get_info(conn_id) do
    case :ets.lookup(@table, conn_id) do
      [{^conn_id, pid, last_activity, conn_type, target}] ->
        {:ok,
         %{
           pid: pid,
           last_activity: last_activity,
           conn_type: conn_type,
           shutdown_target: target
         }}

      [] ->
        :not_found
    end
  end

  @doc """
  Gracefully shuts down all tracked connections.

  This runs in five phases designed to give every protocol a fair chance to
  close cleanly without truncating in-flight HTTP responses:

  1. **Phase 1 — Dispatch gentle signals.** HTTP/2 receives a `GOAWAY`,
     WebSocket receives a `Close(1001)` frame, `:pending` connections (no
     protocol established) are force-killed immediately. HTTP/1.1 / HTTPS
     handlers are NOT signalled here; they rely on the persistent_term
     `:shutting_down` flag check in their keep-alive loops so that a
     mid-request handler finishes its current response before bailing.
  2. **Phase 2 — Soft drain.** Wait up to half of `drain_timeout_ms` (or at
     least 500ms) for handlers to exit naturally. This is where mid-request
     HTTP/1.1 handlers finish their in-flight work.
  3. **Phase 3 — Nudge idle HTTP/1 / HTTPS sockets.** Any HTTP/1 handler still
     alive at this point is parked in a blocking `:gen_tcp.recv` / `:ssl.recv`
     between keep-alive requests and never saw the flag. Call
     `shutdown(socket, :read_write)` on each survivor's socket to unblock the
     recv with `{:error, :closed}`, letting the existing cleanup path run.
  4. **Phase 4 — Hard drain.** Wait the remaining window for the nudged
     handlers (plus any lingering HTTP/2 / WebSocket handlers still draining).
  5. **Phase 5 — Force-kill.** Anything still alive is terminated with
     `Process.exit(pid, :shutdown)`.

  After the main drain, a second ETS snapshot is taken to sweep up any
  connections that registered *after* phase 1 (racy accept-worker handoff).

  Returns `%{drained: N, killed: M, total: T, drained_by_type: %{...},
  killed_by_type: %{...}}`.
  """
  @spec shutdown_all(non_neg_integer()) :: map()
  def shutdown_all(drain_timeout_ms) do
    if table_exists?() do
      do_shutdown_all(drain_timeout_ms)
    else
      empty_shutdown_result()
    end
  end

  defp do_shutdown_all(drain_timeout_ms) do
    entries = :ets.tab2list(@table)
    total = length(entries)
    initial_counts = tally_by_type(entries)
    # Remember which conn_ids we saw in the primary snapshot so the late-sweep
    # doesn't double-count them (handlers don't unregister from ETS on exit
    # during shutdown — their cleanup path may be short-circuited).
    seen_ids = MapSet.new(entries, fn entry -> elem(entry, 0) end)

    Logger.info(
      "[proxy-shutdown] starting graceful shutdown — #{total} active connections: #{format_counts(initial_counts)} (drain_timeout=#{drain_timeout_ms}ms)"
    )

    started_at = System.monotonic_time(:millisecond)

    # Phase 1: dispatch gentle signals.
    {monitored, dispatch_counts} = dispatch_initial_signals(entries)

    dead = dispatch_counts.dead_at_dispatch
    unknown = dispatch_counts.unknown_killed

    dead_str = if dead > 0, do: ", #{dead} already dead", else: ""
    unknown_str = if unknown > 0, do: ", #{unknown} unknown type force-killed", else: ""

    Logger.info(
      "[proxy-shutdown] phase 1 dispatched: " <>
        "#{dispatch_counts.http2} HTTP/2 GOAWAY, " <>
        "#{dispatch_counts.websocket} WebSocket Close(1001), " <>
        "#{dispatch_counts.pending_killed} pending force-killed, " <>
        "#{dispatch_counts.sync_deferred} HTTP/1 / HTTPS deferred to flag-check" <>
        dead_str <> unknown_str
    )

    # Phase 2: soft drain — half the budget or 500ms, whichever is larger,
    # but capped at the total drain budget so small values (e.g. 300ms in
    # tests) don't overshoot and leave hard_deadline already in the past.
    soft_window_ms = min(max(div(drain_timeout_ms, 2), 500), drain_timeout_ms)
    soft_deadline = started_at + soft_window_ms
    {still_alive, drained_soft} = drain_until(monitored, soft_deadline)

    Logger.info(
      "[proxy-shutdown] phase 2 soft drain complete (#{soft_window_ms}ms): " <>
        "#{length(drained_soft)} connections exited naturally, #{length(still_alive)} still active"
    )

    # Phase 3: nudge HTTP/1 / HTTPS sockets still alive so blocking recv unblocks.
    nudge_count = nudge_sync_socket_survivors(still_alive)

    if nudge_count > 0 do
      Logger.info(
        "[proxy-shutdown] phase 3: nudged #{nudge_count} HTTP/1 / HTTPS sockets via shutdown(:read_write)"
      )
    end

    # Phase 4: hard drain — wait the rest of the budget for nudged sockets and
    # any HTTP/2 / WebSocket handlers still mopping up.
    hard_deadline = started_at + drain_timeout_ms
    {survivors, drained_hard} = drain_until(still_alive, hard_deadline)

    Logger.info(
      "[proxy-shutdown] phase 4 hard drain complete: " <>
        "#{length(drained_hard)} additional connections exited, #{length(survivors)} surviving to force-kill"
    )

    # Phase 5: force-kill survivors.
    if survivors != [] do
      Logger.warning(
        "[proxy-shutdown] phase 5: force-killing #{length(survivors)} connection(s) that ignored graceful shutdown"
      )
    end

    force_kill_survivors(survivors)

    # Catch late-registered connections that arrived after our phase-1 snapshot.
    late_result = sweep_late_registrations(drain_timeout_ms, hard_deadline, seen_ids)

    drained_entries = drained_soft ++ drained_hard
    drained_by_type = tally_by_type(drained_entries)
    killed_by_type = tally_by_type(survivors)

    duration_ms = System.monotonic_time(:millisecond) - started_at

    Logger.info(
      "[proxy-shutdown] complete in #{duration_ms}ms — " <>
        "drained #{length(drained_entries)} (#{format_counts(drained_by_type)}), " <>
        "killed #{length(survivors)} (#{format_counts(killed_by_type)}), " <>
        "late sweep: #{late_result.total}"
    )

    %{
      drained: length(drained_entries) + late_result.drained,
      killed: length(survivors) + late_result.killed,
      total: total + late_result.total,
      drained_by_type: merge_counts(drained_by_type, late_result.drained_by_type),
      killed_by_type: merge_counts(killed_by_type, late_result.killed_by_type),
      duration_ms: duration_ms
    }
  end

  # Phase 1: dispatch the right signal per connection type, monitor everything
  # so DOWNs feed back into drain_until.
  #
  # `pending` here is `[{conn_id, pid, ref, conn_type, target}]` so later phases
  # can look at the target without re-querying ETS.
  defp dispatch_initial_signals(entries) do
    counts = %{
      http2: 0,
      websocket: 0,
      pending_killed: 0,
      sync_deferred: 0,
      unknown_killed: 0,
      dead_at_dispatch: 0
    }

    Enum.reduce(entries, {[], counts}, fn
      {conn_id, pid, _last, conn_type, target}, {acc, counts} ->
        if Process.alive?(pid) do
          ref = Process.monitor(pid)
          new_counts = dispatch_signal(conn_type, target, pid, counts)
          {[{conn_id, pid, ref, conn_type, target} | acc], new_counts}
        else
          # Already dead (e.g. mid-cleanup). Still monitor so we capture the
          # DOWN in drain_until — Process.monitor on a dead pid delivers
          # :noproc immediately.
          ref = Process.monitor(pid)

          {[{conn_id, pid, ref, conn_type, target} | acc],
           Map.update!(counts, :dead_at_dispatch, &(&1 + 1))}
        end
    end)
  end

  # Signal dispatch policy — returns updated counts.

  defp dispatch_signal(_conn_type, {:http2, h2_pid}, _tracking_pid, counts) do
    # Streaming H2 codecs (`H2HolderCodec`, a plain receive loop — the legacy
    # GenServer handler was deleted in 024 T074) receive `:graceful_shutdown`
    # so they can emit GOAWAY(NO_ERROR) and drain in-flight streams before
    # exiting. send/2 to a dead pid silently drops, so no rescue is needed.
    send(h2_pid, :graceful_shutdown)
    Map.update!(counts, :http2, &(&1 + 1))
  end

  defp dispatch_signal(_conn_type, {:websocket, ws_pid}, _tracking_pid, counts) do
    # send/2 to a dead pid silently drops the message (no error), so no
    # rescue needed here.
    send(ws_pid, :graceful_shutdown)
    Map.update!(counts, :websocket, &(&1 + 1))
  end

  defp dispatch_signal(_conn_type, {:sync_socket, _socket, _socket_type}, _tracking_pid, counts) do
    # Intentional no-op in phase 1 — mid-request handlers need a chance to
    # finish their in-flight response before we touch the socket. The
    # persistent_term :shutting_down flag check in the keep-alive loop will
    # make them exit naturally; if they're parked in recv, phase 3 will nudge
    # the socket.
    Map.update!(counts, :sync_deferred, &(&1 + 1))
  end

  defp dispatch_signal(:pending, _target, tracking_pid, counts) do
    # No protocol negotiated yet — nothing to drain, kill now.
    # The _target wildcard handles the nil case (normal) and the edge case
    # where set_shutdown_target was called before set_type transitioned away
    # from :pending. Note: if a :pending connection somehow has a
    # {:websocket,...} target, the target-specific clauses above match
    # first (Elixir dispatches on the most specific pattern), so this clause
    # only fires for nil or unrecognized target shapes.
    Process.exit(tracking_pid, :shutdown)
    Map.update!(counts, :pending_killed, &(&1 + 1))
  end

  defp dispatch_signal(conn_type, target, tracking_pid, counts) do
    Logger.warning(
      "[proxy-shutdown] no dispatch handler for type=#{inspect(conn_type)} target=#{inspect(target)} pid=#{inspect(tracking_pid)} — force-killing"
    )

    Process.exit(tracking_pid, :shutdown)
    Map.update!(counts, :unknown_killed, &(&1 + 1))
  end

  # Phase 3: for each survivor whose shutdown_target is a sync_socket, call
  # `shutdown(socket, :read_write)` so the owning handler wakes from its
  # blocking recv. Returns the number of sockets nudged.
  defp nudge_sync_socket_survivors(still_alive) do
    Enum.reduce(still_alive, 0, fn
      {conn_id, _pid, _ref, _conn_type, {:sync_socket, socket, :gen_tcp}}, acc ->
        Logger.debug(
          "[proxy-shutdown] nudging HTTP/1 socket for #{inspect(conn_id)} via :gen_tcp.shutdown"
        )

        try do
          :gen_tcp.shutdown(socket, :read_write)
        catch
          _, _ -> :ok
        end

        acc + 1

      {conn_id, _pid, _ref, _conn_type, {:sync_socket, socket, :ssl}}, acc ->
        Logger.debug(
          "[proxy-shutdown] nudging HTTPS socket for #{inspect(conn_id)} via :ssl.shutdown"
        )

        try do
          :ssl.shutdown(socket, :read_write)
        catch
          _, _ -> :ok
        end

        acc + 1

      _, acc ->
        acc
    end)
  end

  defp force_kill_survivors(survivors) do
    Enum.each(survivors, fn {conn_id, pid, ref, conn_type, _target} ->
      Logger.warning(
        "[proxy-shutdown] force-killing #{format_conn_type(conn_type)} connection #{inspect(conn_id)} pid=#{inspect(pid)}"
      )

      Process.demonitor(ref, [:flush])
      # :kill, not :shutdown — this is the last resort for connections that
      # ignored the graceful signal and the socket nudge. The streaming H2
      # codec (and other trap_exit handlers) convert a :shutdown exit signal
      # into an ignorable {:EXIT, _, :shutdown} message, so :shutdown here
      # left them alive forever while shutdown_all counted them as killed.
      # :kill cannot be trapped.
      Process.exit(pid, :kill)
    end)
  end

  # Wait for monitored handlers to exit until `deadline_ms` (monotonic
  # milliseconds). Returns `{still_alive, drained_entries}`.
  defp drain_until([], _deadline_ms), do: {[], []}

  defp drain_until(pending, deadline_ms) do
    drain_until(pending, [], deadline_ms)
  end

  defp drain_until([], drained_acc, _deadline_ms), do: {[], drained_acc}

  defp drain_until(pending, drained_acc, deadline_ms) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {pending, drained_acc}
    else
      receive do
        {:DOWN, ref, :process, _pid, _reason} ->
          case Enum.split_with(pending, fn {_, _, r, _, _} -> r == ref end) do
            {[matched], rest} ->
              drain_until(rest, [matched | drained_acc], deadline_ms)

            {[], _} ->
              # DOWN from an unrelated monitor (e.g. HttpProxyServer's own
              # handle_info monitor). We're in terminate/2, so the stray
              # consumption is harmless — the GenServer is about to die.
              # Log at debug so it's visible if someone is debugging.
              Logger.debug("[proxy-shutdown] drain_until consumed stray DOWN ref=#{inspect(ref)}")
              drain_until(pending, drained_acc, deadline_ms)
          end
      after
        remaining -> {pending, drained_acc}
      end
    end
  end

  # Phase 6 (catch-up): sweep any connection that registered *after* our main
  # phase-1 snapshot. AcceptWorker spawns handlers that only call register/2
  # after entering the handler body, so there's a tiny race where a newly
  # accepted connection can slip into the tracker after terminate/2 closed the
  # listen socket.
  #
  # The main drain may have finished very quickly (e.g. all early handlers
  # died immediately), so we poll briefly before the snapshot to give
  # race-stragglers time to register.
  defp sweep_late_registrations(drain_timeout_ms, hard_deadline_ms, seen_ids) do
    # Cap for how long we poll for connections that registered after the phase-1
    # snapshot. Production default (300ms) is a courtesy window for the racy
    # accept-worker handoff; tests with deterministic setups (no live accept
    # workers) pin it small so terminate/2 doesn't sit here for nothing.
    max_sweep_ms = Application.get_env(:alternera, :shutdown_late_sweep_max_ms, 300)

    poll_deadline =
      System.monotonic_time(:millisecond) + min(max_sweep_ms, max(div(drain_timeout_ms, 4), 50))

    entries = poll_for_late_entries(seen_ids, poll_deadline)

    if entries == [] do
      %{
        total: 0,
        drained: 0,
        killed: 0,
        drained_by_type: %{},
        killed_by_type: %{}
      }
    else
      Logger.warning(
        "[proxy-shutdown] late-registration sweep: #{length(entries)} connections registered after main snapshot"
      )

      {monitored, _counts} = dispatch_initial_signals(entries)
      remaining = max(hard_deadline_ms - System.monotonic_time(:millisecond), 0)
      # If we already blew the budget, give late registrations a brief courtesy
      # window (200ms) — not the full drain_timeout, to avoid stalling terminate.
      budget = if remaining > 0, do: remaining, else: min(200, drain_timeout_ms)

      deadline = System.monotonic_time(:millisecond) + budget
      {survivors, drained_entries} = drain_until(monitored, deadline)

      nudged = nudge_sync_socket_survivors(survivors)

      # Give nudged HTTP/1 sockets a brief window to exit after the recv
      # unblocks, mirroring the hard-drain phase in the main drain. Only pay
      # the wait if we actually nudged anything and still have budget.
      {final_survivors, nudged_drained} =
        if nudged > 0 do
          nudge_deadline = System.monotonic_time(:millisecond) + min(200, budget)
          drain_until(survivors, nudge_deadline)
        else
          {survivors, []}
        end

      force_kill_survivors(final_survivors)

      %{
        total: length(monitored),
        drained: length(drained_entries) + length(nudged_drained),
        killed: length(final_survivors),
        drained_by_type:
          merge_counts(tally_by_type(drained_entries), tally_by_type(nudged_drained)),
        killed_by_type: tally_by_type(final_survivors)
      }
    end
  end

  # Poll ETS for entries not in the seen set, sleeping briefly between checks,
  # until either an entry appears or the deadline elapses.
  defp poll_for_late_entries(seen_ids, deadline_ms) do
    fresh =
      :ets.tab2list(@table)
      |> Enum.reject(fn entry -> MapSet.member?(seen_ids, elem(entry, 0)) end)

    cond do
      fresh != [] ->
        fresh

      System.monotonic_time(:millisecond) >= deadline_ms ->
        []

      true ->
        Process.sleep(20)
        poll_for_late_entries(seen_ids, deadline_ms)
    end
  end

  # Tally either an ETS row `{conn_id, pid, last_activity, conn_type, target}`
  # or a monitored tuple `{conn_id, pid, ref, conn_type, target}` by conn_type.
  # The two shapes have the same arity, so a single 5-tuple match works for
  # both.
  defp tally_by_type(entries) do
    Enum.reduce(entries, %{}, fn entry, acc ->
      conn_type = elem(entry, 3)
      Map.update(acc, conn_type, 1, &(&1 + 1))
    end)
  end

  defp merge_counts(a, b), do: Map.merge(a, b, fn _k, v1, v2 -> v1 + v2 end)

  defp format_counts(counts) when counts == %{}, do: "<none>"

  defp format_counts(counts) do
    counts
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map_join(", ", fn {type, count} -> "#{count} #{format_conn_type(type)}" end)
  end

  defp empty_shutdown_result do
    %{
      drained: 0,
      killed: 0,
      total: 0,
      drained_by_type: %{},
      killed_by_type: %{},
      duration_ms: 0
    }
  end

  # Private functions

  defp format_conn_type(:pending), do: "pending"
  defp format_conn_type(:http), do: "HTTP"
  defp format_conn_type(:https), do: "HTTPS"
  defp format_conn_type(:http2), do: "HTTP/2"
  defp format_conn_type(:websocket), do: "WebSocket"
  defp format_conn_type(other), do: inspect(other)
end
