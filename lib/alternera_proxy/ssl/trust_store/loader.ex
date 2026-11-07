defmodule AlterneraProxy.SSL.TrustStore.Loader do
  @moduledoc """
  Supervisor child that builds `AlterneraProxy.SSL.TrustStore`'s snapshot
  and keeps it current.

  `init/1` puts the host's store in place as it stands
  (`TrustStore.host_snapshot/0`), so a dial never meets an empty store, and
  returns; `handle_continue/2` then reads the database (`TrustStore.load/0`,
  which seeds Mozilla's list on a first boot), so a slow database does not
  hold up the supervision tree. A failed first read leaves the host's
  store in force and is retried every five seconds until one succeeds.
  The snapshot is rebuilt every `reload_interval_ms/0`, which is also what
  carries a change to instances that share the database without being an
  Erlang cluster, and at once when another node announces a change on
  `TrustStore.pubsub_topic/0`. A write on this node asks for a rebuild
  (`rebuild/0`), which reads the database inside this process: every
  rebuild reads after the write that asked for it and installs in the order
  it read, so two writes at once never leave the older read in place.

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

  # How soon to retry while no database read has succeeded since boot.
  @boot_retry_ms 5_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How often the snapshot is rebuilt (`:trust_store_reload_interval_ms`, default one minute)."
  @spec reload_interval_ms() :: pos_integer()
  def reload_interval_ms,
    do: Application.get_env(:alternera_proxy, :trust_store_reload_interval_ms, 60_000)

  @doc """
  Rebuilds the snapshot after a write (`TrustStore`), retires the pools
  whose trust it takes away and keeps the dropped-root notification in
  step. The read runs in this process, serialized with the periodic and
  announced rebuilds, so it sees the caller's committed write and no
  earlier read can be installed after it. Without a running loader (a
  standalone start) the snapshot is read and put in place by the caller.
  `:error` when the database cannot be read (logged by `TrustStore.load/0`)
  or the loader does not answer in time: the write is committed either way,
  so the caller carries on and the periodic rebuild picks the change up.
  """
  @spec rebuild() :: :ok | :error
  def rebuild do
    case GenServer.whereis(__MODULE__) do
      nil -> reload(false)
      pid -> GenServer.call(pid, :rebuild, 30_000)
    end
  catch
    :exit, reason ->
      Logger.error(
        "[TrustStore] the loader did not rebuild after a write: #{inspect(reason)}; " <>
          "the periodic rebuild will pick the change up"
      )

      :error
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
    case reload(false) do
      :ok ->
        schedule_reload()
        {:noreply, Map.put(state, :loaded?, true)}

      :error ->
        Logger.error(
          "[TrustStore] the trusted roots could not be read at boot; upstream dials " <>
            "trust the host's root store, with no root turned off and nothing blocked, " <>
            "until a re-read succeeds (retrying every #{@boot_retry_ms} ms)"
        )

        Process.send_after(self(), :reload, @boot_retry_ms)
        {:noreply, Map.put(state, :loaded?, false)}
    end
  end

  @impl true
  def handle_call(:rebuild, _from, state) do
    {:reply, reload(), state}
  end

  @impl true
  # Until a first read succeeds the operator's choices are not in force,
  # so a node that booted without the database retries soon, not after the
  # full interval.
  def handle_info(:reload, %{loaded?: false} = state) do
    case reload() do
      :ok ->
        Logger.info("[TrustStore] the trusted roots were read after a failed boot read")
        schedule_reload()
        {:noreply, %{state | loaded?: true}}

      :error ->
        Process.send_after(self(), :reload, @boot_retry_ms)
        {:noreply, state}
    end
  end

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

  # A message this code does not know, from a node on newer code during a
  # rolling deploy (`multi-instance.adoc`, Rolling deploys). A crash here
  # would lose what the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "TrustStore.Loader ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  # `TrustStore.load/0` logs its own failure; the snapshot is kept.
  defp reload(retire? \\ true) do
    case TrustStore.load() do
      {:ok, snapshot} ->
        previous = install_snapshot(snapshot, retire?)
        TrustStore.reconcile_dropped_notification(previous, snapshot)
        :ok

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
