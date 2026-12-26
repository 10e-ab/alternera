defmodule Alternera.Pipelines.Triggers.Coordinator do
  @moduledoc """
  Decides which triggers this node runs, and keeps a
  `Triggers.Runner` for each trigger in each environment it runs in (a
  unit, `Triggers.Unit`): Live and its `environment_ids`, those of
  environments that still exist.

  It reads every enabled trigger at start, when a trigger changes
  (`Triggers.changed/1`), when a node joins or leaves, and every
  `@reconcile_ms` in case a message was missed. For each one:

  - a `one_node` trigger runs here when this node is its owner on the
    store's ring (`PipelineHook.ring_owner/1`, the key
    `{tenant_id, "triggers", id}`, with the environment's id after the
    trigger's for a named environment, so each environment's unit may
    land on another node). While the ring settles two nodes may
    both think so; the lease (`Triggers.Lease`) decides which one runs;
  - a `spread` trigger runs on every member of the ring, each with its
    share of `max_parallel`: split as evenly as it goes, the remainder
    going to the members from the ring's owner of the trigger on, so a
    trigger with fewer loops than nodes runs on the ones the ring picks.

  A runner whose trigger or share changed is given the new settings
  (`Runner.update/3`); one this node no longer runs is stopped
  (`Runner.stop/1`), which lets its runs in flight end. A trigger keeps
  its kind (`Trigger.kind/1`), so an update never turns a runner that
  starts runs into one that reads a source, or back. With triggers
  switched off, every runner is stopped.
  """

  use GenServer

  require Logger

  alias Alternera.Pipelines.Store.Ring
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures

  @reconcile_ms 15_000

  # A node that joined is in the ring a moment later.
  @membership_settle_ms 2_000
  @features_settle_ms 500

  @runners Alternera.Pipelines.Triggers.RunnerSupervisor

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The share of `trigger`'s loops this node runs among `members`, in the
  environment it was put in (`Triggers.Unit.put/2`).
  """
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

  defp owner(trigger) do
    case Unit.environment(trigger) do
      nil -> PipelineHook.ring_owner({trigger.tenant_id, "triggers", trigger.id})
      env -> PipelineHook.ring_owner({trigger.tenant_id, "triggers", trigger.id, env})
    end
  end

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Alternera.PubSub, Triggers.topic())
    TenantFeatures.subscribe()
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

  # Pipelines switched for a tenant (`TenantFeatures`): its triggers stop,
  # or start again. After a moment, since this node's settings cache hears
  # of a switch made on another node at the same time as this does.
  def handle_info({:tenant_features_changed, _tenant_id, :pipelines, _on?}, state) do
    Process.send_after(self(), :reconcile, @features_settle_ms)
    {:noreply, state}
  end

  # A Run now asked on a node that does not run the trigger
  # (`Triggers.run_now/1`): the node that does starts it.
  def handle_info({:run_now, unit}, state) do
    case Runner.whereis(unit) do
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

    Enum.each(running, fn {unit, pid} ->
      unless Map.has_key?(wanted, unit), do: Runner.stop(pid)
    end)

    Enum.each(wanted, fn {unit, {trigger, loops}} ->
      case Map.get(running, unit) do
        # A runner still ending its runs after a stop asks for a reconcile
        # as it goes (`Runner.stopping?/1`): two at once would run more
        # loops than the share, a spread trigger having no lease.
        nil -> unless Runner.stopping?(unit), do: start(trigger, loops)
        pid -> keep(pid, trigger, loops)
      end
    end)
  end

  # The units this node runs, with its share of each.
  defp wanted do
    with {:ok, triggers} <-
           Ash.read(Trigger, action: :enabled, actor: SystemActor.new(), authorize?: false),
         {:ok, environments} <- environment_ids(triggers) do
      members = Ring.members()

      # None of a tenant whose Pipelines feature is off: a queue's messages
      # wait in the queue, and a schedule's times pass.
      triggers
      |> Enum.reject(&TenantFeatures.off?(&1.tenant_id, :pipelines))
      |> Enum.flat_map(fn trigger ->
        for environment_id <- Unit.environments(trigger),
            is_nil(environment_id) or MapSet.member?(environments, environment_id),
            do: Unit.put(trigger, environment_id)
      end)
      |> Enum.map(&{Unit.of(&1), {&1, share(&1, members, node())}})
      |> Enum.filter(fn {_unit, {_trigger, loops}} -> loops > 0 end)
      |> Map.new()
    else
      {:error, error} ->
        Logger.error(
          "[Triggers.Coordinator] Could not read the triggers or environments: #{inspect(error)}"
        )

        # Keep what runs: a failed read is no reason to stop a consumer.
        running()
        |> Enum.flat_map(fn {unit, pid} ->
          case Runner.settings(pid) do
            nil -> []
            settings -> [{unit, settings}]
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
          [{id, _environment_id} = unit] when is_binary(id) -> [{unit, pid}]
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
          "[Triggers.Coordinator] Could not start trigger " <>
            "#{trigger |> Unit.of() |> Unit.label()}: #{inspect(reason)}"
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

  # The ids of the environments named by `triggers` that still exist and
  # run here: a deleted one's id may be left in a trigger until its
  # destroy's cleanup ran, and a remote one (`location` `remote`) runs its
  # triggers on its own installation. Read only when a trigger names one.
  defp environment_ids(triggers) do
    case Enum.flat_map(triggers, &(&1.environment_ids || [])) do
      [] ->
        {:ok, MapSet.new()}

      ids ->
        case Repo.query(
               "SELECT id::text FROM environments WHERE id = ANY($1) AND location = 'local'",
               [
                 ids |> Enum.uniq() |> Enum.map(&Ecto.UUID.dump!/1)
               ]
             ) do
          {:ok, %{rows: rows}} -> {:ok, MapSet.new(rows, fn [id] -> id end)}
          {:error, error} -> {:error, error}
        end
    end
  end
end
