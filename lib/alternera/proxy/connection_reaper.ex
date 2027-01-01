defmodule Alternera.Proxy.ConnectionReaper do
  @moduledoc """
  Monitors per-connection handler processes on behalf of the AcceptWorkers and
  runs `ConnectionTracker` cleanup the moment a handler dies.

  ## Why this exists

  An accepted connection is handled in a spawned process whose `try/.../after`
  block normally unregisters it from `ConnectionTracker` on exit. But that
  handler is linked to per-connection sub-processes (e.g. an `Http2Handler`
  GenServer started via `start_link/2`). If such a sub-process crashes
  abnormally, the link signal kills the handler **without** running its `after`
  block, so the ETS row would leak until the 5-minute `cleanup_stale/0` sweep.

  The AcceptWorker used to `Process.monitor/1` each handler itself, but a worker
  spends most of its life blocked in `:gen_tcp.accept(_, 5000)` and cannot
  service its mailbox while parked there. Under connection churn the `:DOWN`
  messages backed up (100+ deep), delaying cleanup. This dedicated process is
  never blocked, so it drains `:DOWN`s immediately.

  The state maps each monitor to its connection id, so a cleanup deletes the
  connection's rows by key. Finding them by pid
  (`ConnectionTracker.cleanup_by_pid/1`) scans the tracker's tables, a cost
  that grows with the open connections and was paid for every closed one.
  """

  use GenServer

  alias Alternera.Proxy.ConnectionTracker

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Monitor `handler_pid`, the handler of connection `conn_id`, so its exit
  (normal or abnormal) triggers immediate `ConnectionTracker` cleanup.

  Safe to call from a process that is blocked elsewhere — the monitoring happens
  in this dedicated process, not the caller's.
  """
  @spec watch(pid(), term()) :: :ok
  def watch(handler_pid, conn_id) when is_pid(handler_pid) do
    GenServer.cast(__MODULE__, {:watch, handler_pid, conn_id})
  catch
    # Reaper not running (degraded mode) — `cleanup_stale/0` is the backstop.
    :exit, _ -> :ok
  end

  @impl true
  def init(_opts) do
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:watch, handler_pid, conn_id}, state) do
    # Process.monitor on an already-dead pid delivers :DOWN immediately, so the
    # cleanup still runs even if the handler died before this cast was processed.
    {:noreply, Map.put(state, Process.monitor(handler_pid), conn_id)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {conn_id, state} = Map.pop(state, ref)
    ConnectionTracker.unregister(conn_id)
    {:noreply, state}
  end
end
