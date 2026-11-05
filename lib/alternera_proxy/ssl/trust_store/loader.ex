defmodule AlterneraProxy.SSL.TrustStore.Loader do
  @moduledoc """
  Supervisor child that builds `AlterneraProxy.SSL.TrustStore`'s snapshot
  and keeps it current.

  `init/1` puts the host's store in place as it stands
  (`TrustStore.host_snapshot/0`), so a dial never meets an empty store, and
  returns; `handle_continue/2` then reads the database (`TrustStore.load/0`,
  which seeds Mozilla's list on a first boot), so a slow database does not
  hold up the supervision tree.
  The snapshot is rebuilt every `reload_interval_ms/0`, which is also what
  carries a change to instances that share the database without being an
  Erlang cluster, and at once when another node announces a change on
  `TrustStore.pubsub_topic/0`. A write on this node builds the snapshot itself and hands it over
  (`install/1`).

  A rebuild that takes trust away (a root turned off, a certificate
  blocked) retires the upstream pools dialled under the old trust on this
  node: every tenant's when the installation's trust shrank, else only the
  tenants whose own did (`TrustStore.trust_removed/2`). Every node rebuilds,
  so every node retires its own, the pools dialled without a tenant among
  them when the installation's trust shrank.

  A rebuild whose flagged roots (removed by Mozilla, still trusted) differ
  from the last one's raises or resolves the dropped-root notification
  (`TrustStore.reconcile_dropped_notification/2`); so does the first
  database read, so a node that boots sees it.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.SSL.Notifiers.Effects
  alias AlterneraProxy.SSL.TrustStore

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How often the snapshot is rebuilt (`:trust_store_reload_interval_ms`, default one minute)."
  @spec reload_interval_ms() :: pos_integer()
  def reload_interval_ms,
    do: Application.get_env(:alternera_proxy, :trust_store_reload_interval_ms, 60_000)

  @doc """
  Installs a snapshot built by the caller (`TrustStore`, after a write)
  and retires the pools whose trust it takes away. The caller reads the
  database, so a write and its rebuild see the same rows, and keeps the
  notification in step itself, with the snapshot this returns: the one it
  replaced. Without a running loader (a standalone start) the snapshot is
  put in place alone.
  """
  @spec install(TrustStore.snapshot()) :: TrustStore.snapshot() | nil
  def install(snapshot) do
    case GenServer.whereis(__MODULE__) do
      nil ->
        TrustStore.put_snapshot(snapshot)

      pid ->
        GenServer.call(pid, {:install, snapshot}, 30_000)
    end
  end

  @impl true
  def init(_opts) do
    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, TrustStore.pubsub_topic())

    if TrustStore.snapshot() == nil, do: TrustStore.put_snapshot(TrustStore.host_snapshot())

    # The database read runs after `init/1` returns, so the rest of the
    # supervision tree starts meanwhile on the host's store.
    {:ok, %{}, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    # No pool exists yet, and the pool manager may not be running: the
    # first read retires nothing.
    if reload(false) == :error do
      Logger.error(
        "[TrustStore] the trusted roots could not be read at boot; upstream dials " <>
          "trust the host's root store, with no root turned off and nothing blocked, " <>
          "until a re-read succeeds"
      )
    end

    schedule_reload()
    {:noreply, state}
  end

  @impl true
  def handle_call({:install, snapshot}, _from, state) do
    {:reply, install_snapshot(snapshot, true), state}
  end

  @impl true
  def handle_info(:reload, state) do
    _ = reload()
    schedule_reload()
    {:noreply, state}
  end

  def handle_info({:trust_store_changed, origin}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info({:trust_store_changed, origin}, state) do
    Logger.info("[TrustStore] trust changed on #{origin}; reloading")
    _ = reload()
    {:noreply, state}
  end

  # `TrustStore.load/0` logs its own failure; the snapshot is kept.
  defp reload(retire? \\ true) do
    case TrustStore.load() do
      {:ok, snapshot} ->
        previous = install_snapshot(snapshot, retire?)
        TrustStore.reconcile_dropped_notification(previous, snapshot)

      :error ->
        :error
    end
  end

  defp install_snapshot(snapshot, retire?) do
    previous = TrustStore.put_snapshot(snapshot)
    if retire?, do: retire(TrustStore.trust_removed(previous, snapshot))
    previous
  end

  defp retire([]), do: :ok

  defp retire(scope) do
    Logger.warning(
      "[TrustStore] trust was taken away; retiring the upstream pools of " <>
        if(scope == :all, do: "every tenant", else: "tenant(s) #{Enum.join(scope, ", ")}")
    )

    Effects.retire_pools_on_node(scope, :trust_store_changed)
  rescue
    error -> Logger.error("[TrustStore] retiring pools raised: #{inspect(error)}")
  catch
    :exit, reason ->
      Logger.warning(
        "[TrustStore] could not retire pools after a trust change: #{inspect(reason)}"
      )
  end

  defp schedule_reload, do: Process.send_after(self(), :reload, reload_interval_ms())
end
