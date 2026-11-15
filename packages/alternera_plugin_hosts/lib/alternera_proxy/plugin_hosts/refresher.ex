defmodule AlterneraProxy.PluginHosts.Refresher do
  @moduledoc """
  Brings one kind's hosts up to date with the tenant variables they read
  (a host entry's `variables`, `PluginHosts.variables/1`). A member reads
  them once, as it starts (`PluginHosts.Host`), so a saved variable
  reaches it only through a restart.

  `variables_changed/2` names a tenant whose variables changed. For each
  of the tenant's pools on this node that reads variables, a process of
  its own reads the values now and compares them with what each ready
  member started with (`Host.fingerprint/1`); when one differs, it
  restarts the members one at a time (`Pool.rolling_restart/2`), so no
  call fails. A member that is still starting is not compared: it reads
  the values again itself once ready (`PluginHosts.Host`). A member
  waiting out its backoff after a start that failed on them (a variable
  not defined) starts at once (`Host.retry_now/1`). A change while a pool's refresh runs is not lost: the
  refresh runs again when it ends, and finds the members up to date or
  restarts them again.

  A read of the tenant's variables that fails changes nothing: the
  members keep the values they started with, and a warning says so.

  When the values no longer resolve (a variable the entry lists was
  deleted, or a secret no longer decrypts), every ready member is
  restarted at once, each draining its calls in flight first
  (`Host.restart/1`), and none starts again until the variable is defined:
  a host runs with the values its tenant defines, or not at all. A
  warning says so. A rolling restart would wait for a member that cannot
  start.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Host, Pool}

  @doc """
  The ETS table of `kind`'s hosts' secrets that `PluginHosts.host_secrets/3`
  keeps, by host key: this process owns it and clears a tenant's rows when
  its variables change.
  """
  @spec secrets_table(module()) :: atom()
  def secrets_table(kind), do: Module.concat(kind, HostSecrets)

  @doc "The refresher of `kind`'s hosts."
  @spec name(module()) :: atom()
  def name(kind), do: Module.concat(kind, HostRefresher)

  def child_spec(kind),
    do: %{id: {__MODULE__, kind}, start: {__MODULE__, :start_link, [kind]}}

  def start_link(kind), do: GenServer.start_link(__MODULE__, kind, name: name(kind))

  @doc """
  The tenant's variables changed: refresh its pools on this node that
  read variables. Returns at once; a kind whose hosts do not run here
  (its supervisor not started) is passed over.
  """
  @spec variables_changed(module(), String.t()) :: :ok
  def variables_changed(kind, tenant_id) do
    case GenServer.whereis(name(kind)) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:variables_changed, tenant_id})
    end
  end

  @doc """
  Refreshes the pool of `key` (`PluginHosts.key/2`) now, in the calling
  process: `:ok` (up to date, or restarted), `{:error, reasons}` when the
  values do not resolve (the members restarted, not to start again until
  they do), `{:error, :not_found}` with no such pool here, or the error of
  a restart that stopped.
  """
  @spec refresh(module(), {String.t(), String.t()}) :: :ok | {:error, term()}
  def refresh(kind, {tenant_id, name} = key) do
    case Registry.lookup(PluginHosts.registry(kind), {:pool_sup, key}) do
      [{pool, entry}] -> refresh(kind, name, pool, entry, tenant_id)
      [] -> {:error, :not_found}
    end
  end

  defp refresh(kind, name, pool, entry, tenant_id) do
    case PluginHosts.variable_values(tenant_id, PluginHosts.variables(entry)) do
      {:ok, values} ->
        restart_stale(kind, name, pool, entry, values)

      # Not knowing is not "gone": the members keep what they have.
      {:error, :unreadable} ->
        Logger.warning(
          "#{kind.host_label()} plugin host #{name}: its tenant's variables could not be " <>
            "read after a change; its members keep the values they started with"
        )

        {:error, :unreadable}

      {:error, reasons} ->
        stop_members(kind, name, pool, reasons)
    end
  end

  # The values resolve: a member waiting out its backoff after a start
  # that failed on them starts now (`Host.retry_now/1`), and the ready
  # members that hold others restart one at a time. A member still
  # starting checks them itself once ready (`Host`).
  defp restart_stale(kind, name, pool, entry, values) do
    members = Pool.members(pool)
    Enum.each(members, &Host.retry_now/1)
    current = Host.fingerprint(values)

    stale =
      for %{status: :ready, variables: started} <- Enum.map(members, &member_status/1),
          started != current,
          do: started

    if stale == [] do
      :ok
    else
      Logger.info(
        "#{kind.host_label()} plugin host #{name} (tenant #{entry.tenant}): its variables " <>
          "changed, restarting #{length(stale)} member(s) one at a time"
      )

      Pool.rolling_restart(pool)
    end
  end

  # A member that stopped meanwhile has nothing to compare.
  defp member_status(member) do
    Host.status(member)
  catch
    :exit, _reason -> %{status: :gone}
  end

  # Every member drains and stops serving the values the tenant no longer
  # defines; its next start fails until they resolve, and the Host's
  # backoff tries again.
  defp stop_members(kind, name, pool, reasons) do
    Logger.warning(
      "#{kind.host_label()} plugin host #{name}: its variables no longer resolve " <>
        "(#{Enum.join(reasons, "; ")}); restarting its members, which do not start " <>
        "again until they resolve"
    )

    Enum.each(Pool.members(pool), &restart_member/1)
    {:error, reasons}
  end

  # A member that is not ready is starting, or waiting to, and reads the
  # values then; one gone meanwhile has nothing to restart.
  defp restart_member(member) do
    Host.restart(member)
  catch
    :exit, reason ->
      Logger.info(
        "Plugin host refresher: a member was gone before its restart: #{inspect(reason)}"
      )
  end

  @impl true
  def init(kind) do
    :ets.new(secrets_table(kind), [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{kind: kind, running: %{}, again: MapSet.new()}}
  end

  @impl true
  def handle_cast({:variables_changed, tenant_id}, state) do
    # On every node, whether it runs the tenant's hosts or only calls them.
    :ets.match_delete(secrets_table(state.kind), {{tenant_id, :_}, :_, :_})

    state =
      Enum.reduce(PluginHosts.variable_pools(state.kind, tenant_id), state, fn key, state ->
        if Enum.any?(state.running, fn {_ref, running} -> running == key end),
          do: %{state | again: MapSet.put(state.again, key)},
          else: start(key, state)
      end)

    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: running} = state)
      when is_map_key(running, ref) do
    {key, running} = Map.pop(running, ref)
    state = %{state | running: running}

    unless reason == :normal do
      Logger.error(
        "#{state.kind.host_label()} plugin host #{elem(key, 1)}: refreshing its variables " <>
          "failed: #{inspect(reason)}"
      )
    end

    if MapSet.member?(state.again, key),
      do: {:noreply, start(key, %{state | again: MapSet.delete(state.again, key)})},
      else: {:noreply, state}
  end

  def handle_info(other, state) do
    Logger.debug("Plugin host refresher: ignored #{inspect(other)}")
    {:noreply, state}
  end

  # Unlinked and monitored: a rolling restart takes as long as its members
  # take to start, and this process keeps taking changes meanwhile.
  defp start(key, %{kind: kind} = state) do
    {_pid, ref} = spawn_monitor(fn -> refresh(kind, key) end)
    %{state | running: Map.put(state.running, ref, key)}
  end
end
