defmodule Alternera.Testing.Simulator do
  @moduledoc """
  Runs a simulation (`Testing.Simulation`): sends its saved requests through
  the proxy at their rates, answers the calls they lead to by the run's own
  rules, and adds up what happened.

  A run belongs to the node it was started on, which owns its process
  (`Simulator.Run`) and sends its requests (`Simulator.Sender`). The rules and
  the trace ids are on every node (`Simulator.Registry`), so a call is
  answered the same wherever it comes in.

  Its safety does not lie in the sender: every request of the run, sent or
  led to, meets the rules at the door it comes in by, and nothing is dialled
  that a rule and the tenant's allowed hosts (`Testing.SimulatorHost`) do not
  let through (`Simulator.ProxyHook`).
  """

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.User
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator.Plan
  alias Alternera.Testing.Simulator.Recording
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.Testing.Simulator.Run
  alias Alternera.Testing.Simulator.Supervisor, as: Processes

  # A `:running` row is written every few seconds; one this old has no process.
  @stale_after_s 60

  @doc """
  Starts a run of `simulation` as `actor`. `{:error, messages}` says, in
  words, everything that keeps it from starting.
  """
  @spec start(Simulation.t(), term()) :: {:ok, SimulationRun.t()} | {:error, [String.t()]}
  def start(%Simulation{} = simulation, actor) do
    with :ok <- proxy_node(),
         :ok <- switched_on(simulation.tenant_id),
         :ok <- may_run(simulation, actor),
         {:ok, plan} <- Plan.build(simulation, actor) do
      start_run(plan)
    end
  end

  @doc """
  Where a run started now would be sent from: the names of the cluster's
  load nodes (`Alternera.NodeRole`), or none, when this node sends the
  requests itself.
  """
  @spec load_nodes() :: [String.t()]
  def load_nodes, do: Enum.map(Runs.load_nodes(), &to_string/1)

  # A load node has no door for a run's requests to go in at.
  defp proxy_node do
    if Alternera.NodeRole.load?(),
      do: {:error, ["This node only sends simulated requests. Start the run on a proxy node."]},
      else: :ok
  end

  defp switched_on(tenant_id) do
    if TenantFeatures.on?(tenant_id, :simulator),
      do: :ok,
      else: {:error, ["The simulator is turned off for this tenant."]}
  end

  # Who may change the simulation may run it.
  defp may_run(simulation, actor) do
    if Ash.can?({simulation, :update}, actor, tenant: simulation.tenant_id),
      do: :ok,
      else: {:error, ["You may not run simulations in this tenant."]}
  end

  @doc """
  Whether a run that is going may go on: its tenant is not disabled, and who
  started it may still run the simulation. What cannot be read now ends
  nothing.
  """
  @spec may_go_on(map()) :: :ok | {:ended, String.t()}
  def may_go_on(%{tenant_id: tenant_id} = plan) do
    system = SystemActor.new()

    with {:ok, %{disabled: false}} <- Ash.get(Tenant, tenant_id, actor: system),
         {:ok, simulation} <-
           Ash.get(Simulation, plan.simulation_id, actor: system, tenant: tenant_id) do
      starter_may(simulation, plan.started_by_id, system)
    else
      {:ok, %{disabled: true}} ->
        {:ended, "The tenant was disabled."}

      # A deleted simulation ends its run at the next write of the result.
      {:error, error} ->
        Logger.warning("[Simulator] run #{plan.run_id} was not checked: #{inspect(error)}")
        :ok
    end
  end

  # Started by no user.
  defp starter_may(_simulation, nil, _system), do: :ok

  defp starter_may(simulation, user_id, system) do
    with {:ok, %{disabled: false} = user} <- Ash.get(User, user_id, actor: system),
         {:ok, true} <-
           Ash.can({simulation, :update}, user, tenant: simulation.tenant_id, maybe_is: false) do
      :ok
    else
      {:error, %Ash.Error.Invalid{}} ->
        {:ended, "Who started the run is no longer a user."}

      {:error, error} ->
        Logger.warning("[Simulator] who started a run was not checked: #{inspect(error)}")
        :ok

      _disabled_or_refused ->
        {:ended, "Who started the run may no longer run simulations in this tenant."}
    end
  end

  defp start_run(plan) do
    case DynamicSupervisor.start_child(Processes.runs(), {Run, plan}) do
      {:ok, pid} -> {:ok, Run.row(pid)}
      {:error, {:already_started, _pid}} -> {:error, [Run.already_running()]}
      {:error, {:shutdown, {:refused, message}}} -> {:error, [message]}
      {:error, reason} -> not_started(plan, reason)
    end
  end

  defp not_started(plan, reason) do
    Logger.error("[Simulator] simulation #{plan.simulation_id} did not start: #{inspect(reason)}")
    {:error, ["The run could not be started. The error log says why."]}
  end

  @doc "Ends a run at once, on whichever node it goes. `by` is who asked, for its result."
  @spec stop(SimulationRun.t(), String.t()) :: :ok | {:error, :not_running}
  def stop(%SimulationRun{id: run_id}, by) do
    case Runs.part(run_id, :head) do
      %{over_at: nil, owner: owner} -> Run.stop({:run, run_id}, owner, by)
      _over_or_unknown -> {:error, :not_running}
    end
  end

  @doc "Subscribes to `{:simulation_run, run_id, result}`, sent every second of the run."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(run_id), do: Phoenix.PubSub.subscribe(Alternera.PubSub, topic(run_id))

  @doc "Ends `subscribe/1`."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(run_id), do: Phoenix.PubSub.unsubscribe(Alternera.PubSub, topic(run_id))

  @doc false
  def announce(run_id, result),
    do:
      Phoenix.PubSub.broadcast(Alternera.PubSub, topic(run_id), {:simulation_run, run_id, result})

  defp topic(run_id), do: "simulation_run:#{run_id}"

  @doc "The mocks that may answer a request of a run (`Testing.TestMatcher`), as they were at its start."
  @spec mocks(map()) :: [map()]
  def mocks(%{answer: :mock, run_id: run_id, rule: rule_id}),
    do: Runs.part(run_id, {:mocks, rule_id}, [])

  def mocks(_simulated), do: []

  # Never the origin's framing: the body is kept decoded, and the door
  # frames what it sends.
  @unframed ~w(content-encoding content-length transfer-encoding connection keep-alive)

  @doc """
  The recorded answer of a request of a run as a mock (`Testing.TestMatcher`,
  `Testing.TestExecutor`), or nil when its rule does not answer from the
  recording or the recording has no answer for it. It waits the recorded
  time, scaled by the rule's time factor.
  """
  @spec recorded_mock(map()) :: map() | nil
  def recorded_mock(%{answer: :mock, recorded: {:ok, answer}}) do
    headers =
      Map.reject(answer.headers, fn {name, value} ->
        Alternera.HeaderUtils.lower_in?(name, @unframed) or
          Alternera.DataRedactor.redacted?(value)
      end)

    %{
      type: :mock,
      recorded_answer: true,
      name: "Recorded answer",
      status_code: answer.status || 200,
      response_headers: headers,
      response_body: answer.body || "",
      response_delay_ms: round((answer.time_us || 0) * answer.time_factor / 1000)
    }
  end

  def recorded_mock(_simulated), do: nil

  @doc """
  Marks the runs whose process is gone without having written how they ended:
  their node was killed. Called every minute (`Workers.OrphanSweepWorker`).
  """
  @spec sweep_interrupted() :: :ok
  def sweep_interrupted do
    before = DateTime.add(DateTime.utc_now(), -@stale_after_s, :second)
    actor = SystemActor.new()

    SimulationRun
    |> Ash.Query.for_read(:interrupted, %{before: before}, actor: actor)
    |> Ash.read()
    |> case do
      {:ok, runs} -> Enum.each(runs, &interrupted(&1, actor))
      {:error, error} -> Logger.error("[Simulator] the runs were not checked: #{inspect(error)}")
    end

    Recording.sweep_interrupted()
  end

  defp interrupted(run, actor) do
    attrs = %{
      status: :interrupted,
      stop_reason: "The node it ran on stopped.",
      finished_at: run.updated_at
    }

    case SimulationRun.record(run, attrs, actor: actor, tenant: run.tenant_id) do
      {:ok, _run} ->
        :ok

      {:error, error} ->
        Logger.error("[Simulator] run #{run.id} was not ended: #{inspect(error)}")
    end
  end
end
