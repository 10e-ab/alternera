defmodule Alternera.Testing.Simulator.Run do
  @moduledoc """
  One run, from its start to its written result.

  It puts the run on every node (`Simulator.Registry`), starts a sender for
  each share, and each second adds up what the nodes counted, tells whoever
  watches, and looks whether the run must end:

    * its time is out and the last answers are in: `:finished`
    * somebody stopped it, or deleted its simulation: `:stopped`
    * more than `stop_at_failed_percent` of the last ten seconds' requests
      failed, the simulator was turned off, or a node joined the cluster that
      does not know the run: `:failing`
    * its node stops: `:interrupted`

  Ending comes first of everything: the run is over on every node, then its
  connections are closed, then the result is written. A run whose process
  crashes is ended by the registry, and its row is closed by
  `Simulator.sweep_interrupted/0`.

  One run of a simulation goes at a time, in the whole cluster: a run opens
  under a lock every node takes part in, and only when no node has one.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Alternera.Proxy.InternalAuth
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Answers
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.Testing.Simulator.Results
  alias Alternera.Testing.Simulator.Sender
  alias Alternera.Testing.Simulator.Supervisor, as: Processes

  @tick_ms 1_000
  @write_every 5
  @collect_timeout_ms 2_000
  # How long after its end a run takes the counts of the requests its end
  # cut off.
  @settle_ms 500
  @lock_retries 5

  def start_link(plan) do
    GenServer.start_link(__MODULE__, plan,
      name: Processes.name({:simulation, plan.simulation_id})
    )
  end

  @doc "The run's row, as it was written at the start."
  @spec row(pid()) :: SimulationRun.t()
  def row(pid), do: GenServer.call(pid, :row)

  @doc "Ends the run on `owner`. Answers once nothing more of it goes out."
  @spec stop(term(), node(), String.t()) :: :ok | {:error, :not_running}
  def stop(name, owner, by) do
    :erpc.call(owner, __MODULE__, :stop_here, [name, by], 15_000)
  catch
    kind, reason ->
      Logger.error("[Simulator] run #{inspect(name)} was not stopped: #{inspect({kind, reason})}")
      {:error, :not_running}
  end

  @doc false
  def stop_here(name, by), do: GenServer.call(Processes.name(name), {:stop, by}, 12_000)

  @impl true
  def init(plan) do
    Process.flag(:trap_exit, true)
    {:ok, _pid} = Registry.register(Alternera.Testing.Simulator.Names, {:run, plan.run_id}, nil)
    now = DateTime.utc_now()

    head = %{
      simulation_id: plan.simulation_id,
      tenant_id: plan.tenant_id,
      environment_id: plan.environment_id,
      started_ms: DateTime.to_unix(now, :millisecond),
      over_at: nil,
      owner: node()
    }

    case alone(plan, fn -> open(plan, head, now) end) do
      {:ok, row} ->
        Process.send_after(self(), :tick, @tick_ms)
        {:ok, going(plan, row, head)}

      {:refused, message} ->
        {:stop, {:shutdown, {:refused, message}}}
    end
  end

  defp going(plan, row, head) do
    token = InternalAuth.issue(plan.tenant_id, reusable: true, ttl_ms: login_ms(plan))

    %{
      plan: plan,
      row: row,
      head: head,
      token: token,
      senders: start_senders(plan, token),
      results: Results.new(plan),
      ticks: 0,
      sending_until: plan.duration_s + div(Limits.request_timeout_ms(), 1000) + 5
    }
  end

  @doc "What a start is told while the simulation has a run."
  @spec already_running() :: String.t()
  def already_running, do: "This simulation is already running."

  # This process's name keeps a second run off its own node; the lock and the
  # heads, which every node holds, keep it off the others.
  defp alone(plan, open) do
    lock = {{__MODULE__, plan.simulation_id}, self()}

    start = fn ->
      if Runs.going?(plan.simulation_id), do: {:refused, already_running()}, else: open.()
    end

    case :global.trans(lock, start, Runs.nodes(), @lock_retries) do
      :aborted -> {:refused, already_running()}
      result -> result
    end
  end

  defp open(plan, head, now) do
    with {:ok, row} <- create(plan, now),
         {:open, :ok, _row} <-
           {:open, Runs.open(plan.run_id, %{head: head, parts: plan.parts}), row} do
      {:ok, row}
    else
      {:error, reason} ->
        Logger.error("[Simulator] the run was not written: #{inspect(reason)}")
        {:refused, "The run could not be saved."}

      {:open, {:error, message}, row} ->
        Logger.error("[Simulator] run #{plan.run_id} was not started: #{message}")
        Runs.close(plan.run_id)
        write(row, %{status: :interrupted, stop_reason: message, finished_at: DateTime.utc_now()})
        {:refused, "The run could not be started on every node: #{message}."}
    end
  end

  # One share, sent from here. More would be the same sender on other nodes.
  defp start_senders(plan, token) do
    shares = 1

    for index <- 0..(shares - 1), into: MapSet.new() do
      {:ok, pid} =
        Sender.start_link(%{plan: plan, share: {index, shares}, token: token, owner: self()})

      pid
    end
  end

  # The login outlives the last request by a little; the run's end takes it
  # back sooner.
  defp login_ms(plan), do: plan.duration_s * 1000 + Limits.request_timeout_ms() + 60_000

  @impl true
  def handle_call(:row, _from, state), do: {:reply, state.row, state}

  def handle_call({:stop, by}, from, state) do
    silence(state)
    GenServer.reply(from, :ok)
    finish(state, :stopped, "Stopped by #{by}.")
  end

  @impl true
  def handle_info(:tick, state) do
    state = %{collect(state) | ticks: state.ticks + 1}
    second = Runs.second(state.head)
    failing = Results.failing(state.results, second)

    cond do
      TenantFeatures.off?(state.plan.tenant_id, :simulator) ->
        end_run(state, :failing, "The simulator was turned off for this tenant.")

      failing != nil and failing > state.plan.stop_at_failed_percent ->
        end_run(state, :failing, "#{round(failing)}% of the last ten seconds' requests failed.")

      # A request that never settles does not keep the run going.
      second > state.sending_until ->
        end_run(state, :finished, nil)

      true ->
        state |> announce() |> go_on()
    end
  end

  def handle_info({:sent_all, _sender}, state), do: {:noreply, state}

  def handle_info({:drained, sender}, state) do
    state = %{state | senders: MapSet.delete(state.senders, sender)}

    if MapSet.size(state.senders) == 0,
      do: end_run(state, :finished, nil),
      else: {:noreply, state}
  end

  def handle_info({:cluster_changed, joined}, state) do
    end_run(state, :failing, "The node #{joined} joined the cluster and does not know the run.")
  end

  def handle_info({:EXIT, pid, reason}, state) do
    if MapSet.member?(state.senders, pid) do
      Logger.error("[Simulator] the sender of run #{state.plan.run_id} ended: #{inspect(reason)}")
      end_run(state, :failing, "The sender failed. The error log says why.")
    else
      {:noreply, state}
    end
  end

  defp go_on(%{ticks: ticks} = state) do
    if rem(ticks, @write_every) == 0 and write(state.row, progress(state)) == :gone do
      end_run(state, :stopped, "The simulation was deleted.")
    else
      Process.send_after(self(), :tick, @tick_ms)
      {:noreply, state}
    end
  end

  # The node stops, or this process failed. After its own end there is
  # nothing left to do.
  @impl true
  def terminate({:shutdown, :over}, _state), do: :ok

  def terminate(reason, state) do
    silence(state)

    why =
      if reason in [:shutdown, :normal] or match?({:shutdown, _}, reason),
        do: "The node it ran on stopped.",
        else: "The run failed. The error log says why."

    write(state.row, Map.merge(progress(state), ended(:interrupted, why)))
  end

  # -- the end ---------------------------------------------------------------

  defp end_run(state, status, reason) do
    silence(state)
    finish(state, status, reason)
  end

  # Nothing of the run goes out after this: its requests are refused on every
  # node, and its connections, with what waits on them, are closed.
  defp silence(state) do
    with {:error, message} <- Runs.close(state.plan.run_id),
         do:
           Logger.error(
             "[Simulator] run #{state.plan.run_id} may not be over everywhere: #{message}"
           )

    for sender <- state.senders do
      Process.unlink(sender)
      Process.exit(sender, :kill)
    end

    InternalAuth.revoke(state.token)

    # The recorded answers go with the run: what arrives late is refused.
    :erpc.multicall(Runs.nodes(), Answers, :drop, [state.plan.run_id], @collect_timeout_ms)
  end

  defp finish(state, status, reason) do
    Process.sleep(@settle_ms)
    state = collect(state)
    attrs = Map.merge(progress(state), ended(status, reason))
    row = with :gone <- write(state.row, attrs), do: struct(state.row, attrs)
    announce(%{state | row: row})
    {:stop, {:shutdown, :over}, state}
  end

  defp ended(status, reason),
    do: %{status: status, stop_reason: reason, finished_at: DateTime.utc_now()}

  # -- the result ------------------------------------------------------------

  defp collect(state) do
    nodes = Runs.nodes()

    results =
      nodes
      |> :erpc.multicall(Counts, :take, [state.plan.run_id], @collect_timeout_ms)
      |> Enum.zip(nodes)
      |> Enum.reduce(state.results, fn
        {{:ok, counts}, _node}, results ->
          Results.add(results, counts)

        {failure, node}, results ->
          Logger.warning("[Simulator] no counts from #{node}: #{inspect(failure)}")
          results
      end)

    %{state | results: results}
  end

  defp progress(state) do
    %{
      totals: Results.totals(state.results, Runs.second(state.head)),
      series: Results.series(state.results)
    }
  end

  defp announce(state) do
    result =
      Map.merge(progress(state), Map.take(state.row, [:status, :stop_reason, :finished_at]))

    with {:error, error} <- Simulator.announce(state.plan.run_id, result),
         do: Logger.warning("[Simulator] a result was not announced: #{inspect(error)}")

    state
  end

  defp create(plan, now) do
    SimulationRun.create(
      %{
        id: plan.run_id,
        tenant_id: plan.tenant_id,
        simulation_id: plan.simulation_id,
        started_by_id: plan.started_by_id,
        setup: plan.setup,
        node: to_string(node()),
        started_at: now
      },
      actor: SystemActor.new(),
      tenant: plan.tenant_id
    )
  end

  # A result that could not be written is written with the next; the run
  # does not depend on it. `:gone` when the row was deleted with its
  # simulation or tenant.
  defp write(row, attrs) do
    case SimulationRun.record(row, attrs, actor: SystemActor.new(), tenant: row.tenant_id) do
      {:ok, row} ->
        row

      {:error, error} ->
        if deleted?(error) do
          Logger.warning("[Simulator] run #{row.id} was deleted while it was going")
          :gone
        else
          Logger.error("[Simulator] run #{row.id} was not written: #{inspect(error)}")
          struct(row, attrs)
        end
    end
  end

  defp deleted?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &is_struct(&1, Ash.Error.Changes.StaleRecord))

  defp deleted?(_error), do: false
end
