defmodule AlterneraProxy.Pipelines.Schedules.Coordinator do
  @moduledoc """
  Decides which schedules this node runs, and keeps a
  `Schedules.Runner` for each.

  It reads every enabled schedule at start, when a schedule changes
  (`Schedules.changed/1`), when a node joins or leaves, and every
  `@reconcile_ms` in case a message was missed. For each one:

  - a `one_node` schedule runs here when this node is its owner on the
    store's ring (`PipelineHook.ring_owner/1`, the key
    `{tenant_id, "schedules", id}`). While the ring settles two nodes may
    both think so; the lease (`Schedules.Lease`) decides which one runs;
  - a `spread` schedule runs on every member of the ring, each with its
    share of `max_parallel`: split as evenly as it goes, the remainder
    going to the members from the ring's owner of the schedule on, so a
    schedule with fewer loops than nodes runs on the ones the ring picks.

  A runner whose schedule or share changed is given the new settings
  (`Runner.update/3`); one this node no longer runs is stopped
  (`Runner.stop/1`), which lets its runs in flight end. A change of mode
  to or from consume stops the runner too, and a new one starts in the new
  mode once it has ended. Without the
  licence, or with schedules switched off, every runner is stopped.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules
  alias AlterneraProxy.Pipelines.Schedules.Runner
  alias AlterneraProxy.Pipelines.Store.Ring
  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.SystemActor

  @reconcile_ms 15_000

  # A node that joined is in the ring a moment later.
  @membership_settle_ms 2_000

  @runners AlterneraProxy.Pipelines.Schedules.RunnerSupervisor

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The share of `schedule`'s loops this node runs among `members`."
  @spec share(Schedule.t(), [node()], node()) :: non_neg_integer()
  def share(%Schedule{mode: mode, placement: :spread} = schedule, members, me)
      when mode in [:continuous, :consume] do
    members = Enum.sort(members)
    count = length(members)
    owner = owner(schedule)
    first = Enum.find_index(members, &(&1 == owner)) || 0

    case Enum.find_index(members, &(&1 == me)) do
      nil ->
        0

      index ->
        position = rem(index - first + count, count)

        div(schedule.max_parallel, count) +
          if(position < rem(schedule.max_parallel, count), do: 1, else: 0)
    end
  end

  def share(%Schedule{} = schedule, _members, me) do
    if owner(schedule) == me, do: schedule.max_parallel, else: 0
  end

  defp owner(schedule),
    do: PipelineHook.ring_owner({schedule.tenant_id, "schedules", schedule.id})

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, Schedules.topic())
    if Node.alive?(), do: :net_kernel.monitor_nodes(true)
    send(self(), :reconcile)
    {:ok, %{timer: nil}}
  end

  @impl true
  def handle_info(:reconcile, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    reconcile()
    {:noreply, %{state | timer: Process.send_after(self(), :reconcile, @reconcile_ms)}}
  end

  def handle_info({:schedules_changed, _tenant_id}, state) do
    send(self(), :reconcile)
    {:noreply, state}
  end

  # A Run now asked on a node that does not run the schedule
  # (`Schedules.run_now/1`): the node that does starts it.
  def handle_info({:run_now, schedule_id}, state) do
    case Runner.whereis(schedule_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, :run_now)
    end

    {:noreply, state}
  end

  def handle_info({event, _node}, state) when event in [:nodeup, :nodedown] do
    Process.send_after(self(), :reconcile, @membership_settle_ms)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp reconcile do
    wanted = if Schedules.running?(), do: wanted(), else: %{}
    running = running()

    Enum.each(running, fn {id, pid} ->
      unless Map.has_key?(wanted, id), do: Runner.stop(pid)
    end)

    Enum.each(wanted, fn {id, {schedule, loops}} ->
      case Map.get(running, id) do
        # A runner still ending its runs after a stop asks for a reconcile
        # as it goes (`Runner.stopping?/1`): two at once would run more
        # loops than the share, a spread schedule having no lease.
        nil -> unless Runner.stopping?(id), do: start(schedule, loops)
        pid -> keep(pid, schedule, loops)
      end
    end)
  end

  # The schedules this node runs, with its share of each.
  defp wanted do
    case Ash.read(Schedule, action: :enabled, actor: SystemActor.new(), authorize?: false) do
      {:ok, schedules} ->
        members = Ring.members()

        schedules
        |> Enum.map(&{&1.id, {&1, share(&1, members, node())}})
        |> Enum.filter(fn {_id, {_schedule, loops}} -> loops > 0 end)
        |> Map.new()

      {:error, error} ->
        Logger.error("[Schedules.Coordinator] Could not read the schedules: #{inspect(error)}")
        # Keep what runs: a failed read is no reason to stop a consumer.
        running()
        |> Enum.flat_map(fn {id, pid} ->
          case Runner.settings(pid) do
            nil -> []
            settings -> [{id, settings}]
          end
        end)
        |> Map.new()
    end
  end

  defp running do
    @runners
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn
      {_id, pid, _type, _modules} when is_pid(pid) ->
        case Registry.keys(Runner.registry(), pid) do
          [id] when is_binary(id) -> [{id, pid}]
          # A stopping runner is registered as `{:stopping, id}` only.
          _stopping -> []
        end

      _other ->
        []
    end)
    |> Map.new()
  end

  defp start(schedule, loops) do
    case DynamicSupervisor.start_child(@runners, {Runner, {schedule, loops}}) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[Schedules.Coordinator] Could not start schedule #{schedule.id}: #{inspect(reason)}"
        )
    end
  end

  defp keep(pid, schedule, loops) do
    case Runner.settings(pid) do
      {%Schedule{updated_at: at}, ^loops} when at == schedule.updated_at ->
        :ok

      {running, _loops} ->
        if restart?(running, schedule),
          do: Runner.stop(pid),
          else: Runner.update(pid, schedule, loops)

      nil ->
        :ok
    end
  end

  @doc """
  Whether a runner of `running` given `schedule` is stopped rather than
  updated: a runner reads a message source or starts runs, not both, so a
  change of mode to or from consume stops it (its runs and messages end and
  settle, its source closes), and the next reconcile, which the stopping
  runner asks for, starts one in the new mode.
  """
  @spec restart?(Schedule.t(), Schedule.t()) :: boolean()
  def restart?(%Schedule{mode: old}, %Schedule{mode: new}),
    do: old != new and :consume in [old, new]
end
