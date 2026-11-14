defmodule AlterneraProxy.PluginHosts.Pool.Manager do
  @moduledoc """
  Starts and tracks the members of one `PluginHosts.Pool`.

  The members run under the pool's `DynamicSupervisor`, `restart:
  :temporary`: the manager, not the supervisor, decides when one starts. It
  starts `min` at boot and starts another whenever fewer than `min` run. A
  member holds a slot, a number from 1 to `max`: its place in the pool's
  `:counters` (its calls in flight, read by `Pool.call/4` with no message),
  its name (`<pool>/<slot>`) and its log file (`host-<slot>.log`). A new
  member takes the lowest free slot, its counter set to 0, so a member that
  died with calls in flight leaves no count behind.

  A `Host` restarts its own OS process; a member that stops is a `Host`
  process that crashed or was stopped, and the manager learns it from its
  monitor. A member that stopped normally (`Host.retire/1`) is replaced at
  once when fewer than `min` run. One that crashed is replaced after a
  backoff that doubles with each crash of the last minute, from 1 s
  to 30 s, so a member that crashes as it starts costs a
  start every 30 s, not a loop.
  """

  use GenServer

  require Logger

  # How long after a failed start or a crash the manager starts another,
  # doubling with each crash within @crash_window_ms.
  @retry_ms 1_000
  @retry_max_ms 30_000
  @crash_window_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def child_spec(opts),
    do: %{id: :manager, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}

  @doc "The running members' pids, by slot."
  @spec members(GenServer.server()) :: [pid()]
  def members(manager), do: GenServer.call(manager, :members)

  @doc """
  Starts one more member, beyond `min` but not past `max`: `{:ok, pid}`,
  or `{:error, :full}` when `max` run, or the start's error.
  """
  @spec add(GenServer.server()) :: {:ok, pid()} | {:error, term()}
  def add(manager), do: GenServer.call(manager, :add)

  @impl true
  def init(opts) do
    state = %{
      pool_sup: Keyword.fetch!(opts, :pool_sup),
      name: Keyword.fetch!(opts, :name),
      min: Keyword.fetch!(opts, :min),
      max: Keyword.fetch!(opts, :max),
      member: Keyword.fetch!(opts, :member),
      counters: Keyword.fetch!(opts, :counters),
      members: nil,
      slots: %{},
      monitors: %{},
      retry: nil,
      crashes: []
    }

    {:ok, state, {:continue, :start}}
  end

  # The pool's supervisor answers once its init is done, which is after this
  # process's init: so the DynamicSupervisor is looked up here, not there.
  @impl true
  def handle_continue(:start, state) do
    {_id, members, _type, _modules} =
      state.pool_sup
      |> Supervisor.which_children()
      |> List.keyfind(:members, 0)

    {:noreply, fill(%{state | members: members})}
  end

  @impl true
  def handle_call(:members, _from, state) do
    pids = state.slots |> Enum.sort() |> Enum.map(fn {_slot, pid} -> pid end)
    {:reply, pids, state}
  end

  def handle_call(:add, _from, state) do
    if map_size(state.slots) >= state.max do
      {:reply, {:error, :full}, state}
    else
      case start_member(state) do
        {:ok, state, pid} -> {:reply, {:ok, pid}, state}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {slot, monitors} ->
        state = %{state | monitors: monitors, slots: Map.delete(state.slots, slot)}

        if reason in [:normal, :shutdown] do
          {:noreply, fill(state)}
        else
          {:noreply, crashed(state, slot, reason)}
        end
    end
  end

  def handle_info(:retry, state), do: {:noreply, fill(%{state | retry: nil})}

  # A crash waits out the backoff before the next start; a retry already
  # due keeps its time.
  defp crashed(state, slot, reason) do
    now = System.monotonic_time(:millisecond)
    crashes = [now | Enum.filter(state.crashes, &(&1 > now - @crash_window_ms))]
    delay = min(@retry_ms * Integer.pow(2, length(crashes) - 1), @retry_max_ms)

    Logger.error(
      "Plugin host pool #{state.name}: member #{state.name}/#{slot} stopped: " <>
        "#{inspect(reason)}; #{length(crashes)} crash(es) in the last minute, " <>
        "next start in #{delay} ms"
    )

    schedule_retry(%{state | crashes: crashes}, delay)
  end

  # Starts members until `min` run, or until a start fails (then tries
  # again in @retry_ms).
  defp fill(state) do
    if map_size(state.slots) < state.min do
      case start_member(state) do
        {:ok, state, _pid} -> fill(state)
        {:error, _reason} -> schedule_retry(state, @retry_ms)
      end
    else
      state
    end
  end

  defp start_member(state) do
    slot = Enum.find(1..state.max, &(not Map.has_key?(state.slots, &1)))
    :counters.put(state.counters, slot, 0)
    spec = Supervisor.child_spec(state.member.(slot), restart: :temporary)

    case DynamicSupervisor.start_child(state.members, spec) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        state = %{
          state
          | slots: Map.put(state.slots, slot, pid),
            monitors: Map.put(state.monitors, ref, slot)
        }

        {:ok, state, pid}

      {:error, reason} ->
        Logger.error(
          "Plugin host pool #{state.name}: starting member #{state.name}/#{slot} failed: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  end

  defp schedule_retry(%{retry: nil} = state, delay),
    do: %{state | retry: Process.send_after(self(), :retry, delay)}

  defp schedule_retry(state, _delay), do: state
end
