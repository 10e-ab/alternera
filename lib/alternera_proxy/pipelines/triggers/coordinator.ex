defmodule AlterneraProxy.Pipelines.Triggers.Coordinator do
  @moduledoc """
  Decides which triggers this node runs, and keeps a
  `Triggers.Runner` for each.

  It reads every enabled trigger at start, when a trigger changes
  (`Triggers.changed/1`), when a node joins or leaves, and every
  `@reconcile_ms` in case a message was missed. For each one:

  - a `one_node` trigger runs here when this node is its owner on the
    store's ring (`PipelineHook.ring_owner/1`, the key
    `{tenant_id, "triggers", id}`). While the ring settles two nodes may
    both think so; the lease (`Triggers.Lease`) decides which one runs;
  - a `spread` trigger runs on every member of the ring, each with its
    share of `max_parallel`: split as evenly as it goes, the remainder
    going to the members from the ring's owner of the trigger on, so a
    trigger with fewer loops than nodes runs on the ones the ring picks.

  A runner whose trigger or share changed is given the new settings
  (`Runner.update/3`); one this node no longer runs is stopped
  (`Runner.stop/1`), which lets its runs in flight end. A trigger keeps
  its kind (`Trigger.kind/1`), so an update never turns a runner that
  starts runs into one that reads a source, or back. Without the
  licence, or with triggers switched off, every runner is stopped.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Pipelines.Store.Ring
  alias AlterneraProxy.Pipelines.Trigger
  alias AlterneraProxy.Pipelines.Triggers
  alias AlterneraProxy.Pipelines.Triggers.Runner
  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.SystemActor

  @reconcile_ms 15_000

  # A node that joined is in the ring a moment later.
  @membership_settle_ms 2_000

  @runners AlterneraProxy.Pipelines.Triggers.RunnerSupervisor

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The share of `trigger`'s loops this node runs among `members`."
  @spec share(Trigger.t(), [node()], node()) :: non_neg_integer()
  def share(%Trigger{mode: mode, placement: :spread} = trigger, members, me)
      when mode in [:continuous, :source] do
    members = Enum.sort(members)
    count = length(members)
    owner = owner(trigger)
    first = Enum.find_index(members, &(&1 == owner)) || 0

    case Enum.find_index(members, &(&1 == me)) do
      nil ->
        0

      index ->
        position = rem(index - first + count, count)

        div(trigger.max_parallel, count) +
          if(position < rem(trigger.max_parallel, count), do: 1, else: 0)
    end
  end

  def share(%Trigger{} = trigger, _members, me) do
    if owner(trigger) == me, do: trigger.max_parallel, else: 0
  end

  defp owner(trigger),
    do: PipelineHook.ring_owner({trigger.tenant_id, "triggers", trigger.id})

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, Triggers.topic())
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

  def handle_info({:triggers_changed, _tenant_id}, state) do
    send(self(), :reconcile)
    {:noreply, state}
  end

  # A Run now asked on a node that does not run the trigger
  # (`Triggers.run_now/1`): the node that does starts it.
  def handle_info({:run_now, trigger_id}, state) do
    case Runner.whereis(trigger_id) do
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
    wanted = if Triggers.running?(), do: wanted(), else: %{}
    running = running()

    Enum.each(running, fn {id, pid} ->
      unless Map.has_key?(wanted, id), do: Runner.stop(pid)
    end)

    Enum.each(wanted, fn {id, {trigger, loops}} ->
      case Map.get(running, id) do
        # A runner still ending its runs after a stop asks for a reconcile
        # as it goes (`Runner.stopping?/1`): two at once would run more
        # loops than the share, a spread trigger having no lease.
        nil -> unless Runner.stopping?(id), do: start(trigger, loops)
        pid -> keep(pid, trigger, loops)
      end
    end)
  end

  # The triggers this node runs, with its share of each.
  defp wanted do
    case Ash.read(Trigger, action: :enabled, actor: SystemActor.new(), authorize?: false) do
      {:ok, triggers} ->
        members = Ring.members()

        triggers
        |> Enum.map(&{&1.id, {&1, share(&1, members, node())}})
        |> Enum.filter(fn {_id, {_trigger, loops}} -> loops > 0 end)
        |> Map.new()

      {:error, error} ->
        Logger.error("[Triggers.Coordinator] Could not read the triggers: #{inspect(error)}")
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

  defp start(trigger, loops) do
    case DynamicSupervisor.start_child(@runners, {Runner, {trigger, loops}}) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[Triggers.Coordinator] Could not start trigger #{trigger.id}: #{inspect(reason)}"
        )
    end
  end

  defp keep(pid, trigger, loops) do
    case Runner.settings(pid) do
      {%Trigger{updated_at: at}, ^loops} when at == trigger.updated_at ->
        :ok

      {_running, _loops} ->
        Runner.update(pid, trigger, loops)

      nil ->
        :ok
    end
  end
end
