defmodule Alternera.Testing.Simulator.Run do
  @moduledoc """
  One run, from its start to its written result.

  It puts the run on every node (`Simulator.Registry`), starts a sender for
  each share, and each second adds up what the nodes counted, tells whoever
  watches, and looks whether the run must end. With no load node in the
  cluster (`Alternera.NodeRole`) the run has one share, sent from its own
  node. With load nodes it has one share for each, sent from there to this
  node's doors (`Simulator.Door`), and this node sends nothing itself. A load
  node that joins later takes no part in a run that is going.

  The run ends when:

    * its time is out and the last answers are in: `:finished`
    * somebody stopped it, or deleted its simulation, or who started it may
      no longer run it, or its tenant was disabled: `:stopped`
    * more than `stop_at_failed_percent` of the last ten seconds' requests
      failed, or of the last twenty in a slower run, the simulator was turned off, or a node joined the cluster that
      does not know the run: `:failing`
    * its node stops: `:interrupted`

  A load node that is lost, or whose sender fails, does not end the run
  while another share goes on: its share's steady requests that were not
  sent are counted as not sent, and the result names the node and the second
  (`"sent_from"` in the totals). With the last share lost the run is
  `:failing`.

  Ending comes first of everything: the run is over on every node, then its
  connections are closed, then the result is written. A run whose process
  crashes is ended by the registry, and its row is closed by
  `Simulator.sweep_interrupted/0`.

  One run of a simulation goes at a time, in the whole cluster: a run opens
  under a lock every node takes part in, and only when no node has one. So
  many runs go at once for a tenant and on a node (`Simulator.Limits.max_runs/0`).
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
  alias Alternera.Testing.Simulator.Door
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
  @limits_retries 10
  # How far ahead the senders on load nodes start, so that each has its share
  # before the moment, and a little more for each node.
  @start_ahead_ms 1_000
  @start_ahead_per_node_ms 200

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

    # Read before the run is opened: a load node that joins after that does
    # not know the run, and would send without counting.
    load_nodes = Runs.load_nodes()

    case alone(plan, fn -> open(plan, head, now) end) do
      {:ok, row} ->
        Process.send_after(self(), :tick, @tick_ms)
        {:ok, going(plan, row, head, load_nodes)}

      {:refused, message} ->
        {:stop, {:shutdown, {:refused, message}}}
    end
  end

  defp going(plan, row, head, load_nodes) do
    ahead_ms = start_ahead_ms(load_nodes)

    # Good for this run's requests alone, and from the load nodes' own
    # addresses besides this machine.
    token =
      InternalAuth.issue(plan.tenant_id,
        reusable: true,
        run_id: plan.run_id,
        remote: Door.addresses(load_nodes),
        ttl_ms: login_ms(plan) + ahead_ms
      )

    {senders, unstarted} = start_senders(plan, token, load_nodes, ahead_ms)
    if map_size(senders) == 0, do: send(self(), :no_sender)

    state = %{
      plan: plan,
      row: row,
      head: head,
      token: token,
      senders: senders,
      # The nodes the run is sent from, with what each has sent and when it
      # was lost.
      sent_from: for(node <- sending_nodes(load_nodes), do: {node, %{sent: 0, rows: %{}}}),
      lost: %{},
      results: Results.new(plan),
      ticks: 0,
      sending_until: plan.duration_s + div(Limits.request_timeout_ms() + ahead_ms, 1000) + 5
    }

    Enum.reduce(unstarted, state, &lose(&2, &1))
  end

  defp sending_nodes([]), do: [node()]
  defp sending_nodes(load_nodes), do: load_nodes

  defp start_ahead_ms([]), do: 0
  defp start_ahead_ms(nodes), do: @start_ahead_ms + @start_ahead_per_node_ms * length(nodes)

  @doc "What a start is told while the simulation has a run."
  @spec already_running() :: String.t()
  def already_running, do: "This simulation is already running."

  # This process's name keeps a second run off its own node; the lock and the
  # heads, which every node holds, keep it off the others.
  defp alone(plan, open) do
    lock = {{__MODULE__, plan.simulation_id}, self()}

    start = fn ->
      if Runs.going?(plan.simulation_id),
        do: {:refused, already_running()},
        else: within_limits(plan, open)
    end

    case :global.trans(lock, start, Runs.nodes(), @lock_retries) do
      :aborted -> {:refused, already_running()}
      result -> result
    end
  end

  # Counted and opened under one lock of the cluster's, taken after the
  # simulation's own, so that starts at once do not all find room.
  defp within_limits(plan, open) do
    start = fn ->
      max = Limits.max_runs()

      cond do
        length(Runs.active(plan.tenant_id)) >= max.tenant ->
          {:refused,
           "This tenant has #{max.tenant} runs going, the most at once. Stop one first."}

        Runs.owned(node()) >= max.node ->
          {:refused, "This proxy has #{max.node} runs going, the most at once. Try again later."}

        true ->
          open.()
      end
    end

    case :global.trans({{__MODULE__, :limits}, self()}, start, Runs.nodes(), @limits_retries) do
      :aborted -> {:refused, "Other runs are starting. Try again."}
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

  # One share for each node that sends: this one, or every load node. A
  # load node whose sender does not start is lost from the first second.
  defp start_senders(plan, token, load_nodes, ahead_ms) do
    nodes = sending_nodes(load_nodes)
    shares = length(nodes)
    start_ms = if load_nodes != [], do: System.system_time(:millisecond) + ahead_ms

    arg = %{plan: plan, token: token, owner: self(), door: Door.here(), start_ms: start_ms}

    nodes
    |> Enum.with_index()
    |> Enum.reduce({%{}, []}, fn {node, index}, {senders, unstarted} ->
      share = %{node: node, share: {index, shares}}

      case Sender.start(node, Map.put(arg, :share, share.share)) do
        {:ok, pid} ->
          Process.monitor(pid)
          {Map.put(senders, pid, share), unstarted}

        {:error, reason} ->
          Logger.error("[Simulator] run #{plan.run_id}: no sender on #{node}: #{inspect(reason)}")

          {senders, [share | unstarted]}
      end
    end)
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

      state.plan.prepares? and TenantFeatures.off?(state.plan.tenant_id, :pipelines) ->
        end_run(state, :failing, "Pipelines were turned off for this tenant.")

      reason = rem(state.ticks, Limits.check_starter_s()) == 0 && ended_right(state.plan) ->
        end_run(state, :stopped, reason)

      failing != nil and elem(failing, 0) > state.plan.stop_at_failed_percent ->
        end_run(state, :failing, failing_words(failing))

      # A request that never settles does not keep the run going.
      second > state.sending_until ->
        end_run(state, :finished, nil)

      true ->
        state |> announce() |> go_on()
    end
  end

  def handle_info({:sent_all, _sender}, state), do: {:noreply, state}

  def handle_info({:drained, sender}, state) do
    state = %{state | senders: Map.delete(state.senders, sender)}

    if map_size(state.senders) == 0,
      do: end_run(state, :finished, nil),
      else: {:noreply, state}
  end

  def handle_info(:no_sender, state),
    do: end_run(state, :failing, "No node could send the run. The error log says why.")

  def handle_info({:cluster_changed, joined}, state) do
    end_run(state, :failing, "The node #{joined} joined the cluster and does not know the run.")
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    case Map.pop(state.senders, pid) do
      {nil, _senders} ->
        {:noreply, state}

      {%{node: node} = sender, senders} ->
        Logger.error(
          "[Simulator] the sender of run #{state.plan.run_id} on #{node} ended: #{inspect(reason)}"
        )

        state = %{state | senders: senders}

        cond do
          node == node() ->
            end_run(state, :failing, "The sender failed. The error log says why.")

          map_size(senders) == 0 ->
            state = lose(state, sender)
            end_run(state, :failing, "The last load node of the run, #{node}, was lost.")

          true ->
            {:noreply, lose(state, sender)}
        end
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  defp failing_words({percent, :seconds}),
    do: "#{round(percent)}% of the last ten seconds' requests failed."

  defp failing_words({percent, :requests}),
    do: "#{round(percent)}% of the last 20 requests failed."

  # Nobody watches a run that goes on for a day: it ends with the right of
  # who started it, or with its tenant. Nil when both stand, or cannot be
  # read now.
  defp ended_right(plan) do
    case Simulator.may_go_on(plan) do
      :ok -> nil
      {:ended, reason} -> reason
    end
  end

  # A share that ends before its time: what it had left of the steady rows
  # is counted as not sent, in the second it was lost.
  defp lose(state, %{node: node, share: {index, shares}}) do
    state = collect(state)
    second = Runs.second(state.head)

    done =
      state.sent_from |> List.keyfind(node, 0, {node, %{rows: %{}}}) |> elem(1) |> Map.get(:rows)

    counts =
      for row <- state.plan.rows,
          total = ceil(row.per_second * state.plan.duration_s),
          share = max(ceil((total - index) / shares), 0),
          left = share - Map.get(done, row.id, 0),
          left > 0,
          field <- [:not_sent, {:problem, "The load node #{node} was lost."}] do
        {{second, :sent, row.id, field}, left}
      end

    %{
      state
      | lost: Map.put(state.lost, node, second),
        results: Results.add(state.results, counts)
    }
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

    for {sender, _share} <- state.senders, do: Process.exit(sender, :kill)

    InternalAuth.revoke(state.token)

    # The recorded answers go with the run: what arrives late is refused.
    :erpc.multicall(Runs.all_nodes(), Answers, :drop, [state.plan.run_id], @collect_timeout_ms)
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
    nodes = Runs.all_nodes()

    nodes
    |> :erpc.multicall(Counts, :take, [state.plan.run_id], @collect_timeout_ms)
    |> Enum.zip(nodes)
    |> Enum.reduce(state, fn
      {{:ok, counts}, node}, state ->
        %{
          state
          | results: Results.add(state.results, counts),
            sent_from: sent_from(state.sent_from, node, counts)
        }

      # A lost node is said once, where it is lost (`lose/2`).
      {failure, node}, state ->
        if not Map.has_key?(state.lost, node),
          do: Logger.warning("[Simulator] no counts from #{node}: #{inspect(failure)}")

        state
    end)
  end

  # What a sending node has sent, and how far it is into each row's share
  # (a request it could not send is behind it too).
  defp sent_from(sent_from, node, counts) do
    case List.keyfind(sent_from, node, 0) do
      nil ->
        sent_from

      {node, tally} ->
        tally =
          Enum.reduce(counts, tally, fn
            {{_second, :sent, row, field}, amount}, tally when field in [:sent, :not_sent] ->
              tally = %{tally | rows: Map.update(tally.rows, row, amount, &(&1 + amount))}
              if field == :sent, do: %{tally | sent: tally.sent + amount}, else: tally

            _other, tally ->
              tally
          end)

        List.keystore(sent_from, node, 0, {node, tally})
    end
  end

  defp progress(state) do
    totals =
      state.results
      |> Results.totals(Runs.second(state.head))
      |> Map.put(
        "sent_from",
        for {node, tally} <- state.sent_from do
          %{
            "node" => to_string(node),
            "load_node" => node != node(),
            "sent" => tally.sent,
            "lost_at_s" => Map.get(state.lost, node)
          }
        end
      )

    %{totals: totals, series: Results.series(state.results)}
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
