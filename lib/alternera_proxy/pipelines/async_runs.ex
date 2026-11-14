defmodule AlterneraProxy.Pipelines.AsyncRuns do
  @moduledoc """
  The runs of Async steps (`Pipelines.Constructs.Async`) in flight on this
  node, and the slots that bound them.

  `start/4` starts a run's task under `AlterneraProxy.TaskSupervisor` when
  a slot is free, monitors it and counts it against its tenant and, with a
  `max_parallel`, against its step; the task's end, however it ends, gives
  the slots back. Starting and counting happen in this one process, so two
  steps never take the last slot together, and a run killed outright still
  frees its slot.

  The tenant's limit is `tenant_cap/1`: the tenant's `max_async_runs`
  setting (`Settings.max_async_runs/1`, default 50), which `config
  :alternera_proxy, :max_async_runs` overrides for every tenant when set
  (the tests). The counts are this node's: a tenant on three nodes can
  have three times as many runs in flight.

  Nothing is queued: a step that finds no slot is refused at once, and its
  `when_full` decides what that does to the exchange.

  The counts are this process's state, so each run is linked to it as well
  as monitored, and it traps exits: a run that crashes only sends it an
  exit it ignores (its `:DOWN` frees the slot), while a crash of this
  process takes the runs in flight with it. A restarted counter therefore
  starts from no runs because there are none, never from counts it forgot
  while the runs went on past the cap. A run cut short so is lost, as one
  in flight when the proxy stops is.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Settings

  @typedoc "What a step's runs are counted under: its pipeline's id and its own."
  @type step_key :: {String.t() | nil, String.t() | nil}

  @doc "Starts the counter, registered under this module's name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The most runs `tenant_id` may have in flight on this node."
  @spec tenant_cap(String.t() | nil) :: non_neg_integer()
  def tenant_cap(tenant_id) do
    case Application.get_env(:alternera_proxy, :max_async_runs) do
      cap when is_integer(cap) -> cap
      nil -> Settings.max_async_runs(tenant_id)
    end
  end

  @doc """
  Runs `fun` in a task of its own when `tenant_id` and the step (`step_key`,
  bounded by `max_parallel` when not nil) have a slot free: `{:ok, pid}`.
  `{:full, :tenant}` or `{:full, :step}` when one has none, and nothing
  runs. `{:error, message}` when the counter cannot be reached (logged).

  The task runs with `$callers` set to the process that asked, as the
  runner's own step tasks do, though it may outlive it.
  """
  @spec start(String.t() | nil, step_key(), pos_integer() | nil, (-> term())) ::
          {:ok, pid()} | {:full, :tenant | :step} | {:error, String.t()}
  def start(tenant_id, step_key, max_parallel, fun) when is_function(fun, 0) do
    callers = [self() | Process.get(:"$callers", [])]

    GenServer.call(
      __MODULE__,
      {:start, tenant_id, step_key, max_parallel, tenant_cap(tenant_id), callers, fun}
    )
  catch
    :exit, {:timeout, _call} = reason ->
      Logger.error("[AsyncRuns] could not start an async run: #{inspect(reason)}")
      {:error, "the async run counter did not answer in time"}

    :exit, reason ->
      Logger.error("[AsyncRuns] could not start an async run: #{inspect(reason)}")
      {:error, "the async run counter is not available"}
  end

  @doc """
  The runs in flight for `tenant_id` on this node; 0 when the counter
  cannot be reached (logged), which then holds no runs either.
  """
  @spec in_flight(String.t() | nil) :: non_neg_integer()
  def in_flight(tenant_id), do: count({:in_flight, tenant_id})

  @doc "The runs of the step `step_key` in flight on this node; 0 as `in_flight/1`."
  @spec step_in_flight(step_key()) :: non_neg_integer()
  def step_in_flight(step_key), do: count({:step_in_flight, step_key})

  defp count(request) do
    GenServer.call(__MODULE__, request)
  catch
    :exit, reason ->
      Logger.error("[AsyncRuns] could not count async runs: #{inspect(reason)}")
      0
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{tenants: %{}, steps: %{}, runs: %{}}}
  end

  @impl true
  def handle_call({:start, tenant_id, step_key, max_parallel, cap, callers, fun}, _from, state) do
    cond do
      Map.get(state.tenants, tenant_id, 0) >= cap ->
        {:reply, {:full, :tenant}, state}

      is_integer(max_parallel) and Map.get(state.steps, step_key, 0) >= max_parallel ->
        {:reply, {:full, :step}, state}

      true ->
        start_task(tenant_id, step_key, callers, fun, state)
    end
  end

  def handle_call({:in_flight, tenant_id}, _from, state),
    do: {:reply, Map.get(state.tenants, tenant_id, 0), state}

  def handle_call({:step_in_flight, step_key}, _from, state),
    do: {:reply, Map.get(state.steps, step_key, 0), state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.runs, ref) do
      {{tenant_id, step_key}, runs} ->
        {:noreply,
         %{
           state
           | runs: runs,
             tenants: down(state.tenants, tenant_id),
             steps: down(state.steps, step_key)
         }}

      {nil, _runs} ->
        {:noreply, state}
    end
  end

  # A linked run's end: its `:DOWN` above frees the slot.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp start_task(tenant_id, step_key, callers, fun, state) do
    task = fn ->
      Process.put(:"$callers", callers)
      fun.()
    end

    case Task.Supervisor.start_child(AlterneraProxy.TaskSupervisor, task) do
      {:ok, pid} ->
        Process.link(pid)
        ref = Process.monitor(pid)

        state = %{
          state
          | runs: Map.put(state.runs, ref, {tenant_id, step_key}),
            tenants: Map.update(state.tenants, tenant_id, 1, &(&1 + 1)),
            steps: Map.update(state.steps, step_key, 1, &(&1 + 1))
        }

        {:reply, {:ok, pid}, state}

      {:error, reason} ->
        Logger.error("[AsyncRuns] could not start an async run's task: #{inspect(reason)}")
        {:reply, {:error, "the async run could not be started"}, state}
    end
  end

  defp down(counts, key) do
    case Map.get(counts, key, 0) do
      count when count <= 1 -> Map.delete(counts, key)
      count -> Map.put(counts, key, count - 1)
    end
  end
end
