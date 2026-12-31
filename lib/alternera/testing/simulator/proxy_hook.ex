defmodule Alternera.Testing.Simulator.ProxyHook do
  @moduledoc """
  The simulator's answers to the proxy (`Proxy.Interceptors.SimulationHook`):
  which run a request belongs to, which rule it falls under, whether it may
  be sent on, and the counting of what became of it.

  A run that is over keeps its answers for a while (`Simulator.Registry`):
  its late requests are refused, never taken for ordinary traffic.
  """

  @behaviour Alternera.Proxy.Interceptors.SimulationHook

  require Logger

  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Proxy.ClientLimits.Rate
  alias Alternera.Proxy.Simulated
  alias Alternera.Testing.Simulator.Answers
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Hosts
  alias Alternera.Testing.Simulator.Links
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.Testing.Simulator.Rules

  # A run's result lists this many different calls apart, the rest of a send
  # row's together.
  @max_calls 500
  @links_timeout_ms 5_000

  @impl true
  def children, do: [Alternera.Testing.Simulator.Supervisor]

  @impl true
  def arrive(tenant_id, trace_id) do
    case Runs.arrive(trace_id) do
      %{head: %{tenant_id: ^tenant_id} = head} = arrival ->
        %Simulated{
          run_id: arrival.run_id,
          row: arrival.row,
          environment_id: head.environment_id,
          secret_token: arrival.secret_token,
          source: arrival.source,
          trace: arrival.trace,
          sent?: arrival.first?,
          over?: head.over_at != nil
        }

      _none_or_another_tenants ->
        nil
    end
  end

  @impl true
  def decide(%Simulated{over?: true} = simulated, _request), do: %{simulated | answer: :none}

  def decide(%Simulated{} = simulated, request) do
    rules = Runs.part(simulated.run_id, :rules, [])
    variables = Runs.part(simulated.run_id, :variables, %{})

    request = WireSecrets.unstamp_request(request)

    case Rules.find(rules, request, variables) do
      :rest ->
        rest(simulated, request)

      %{answer: :recorded} = rule ->
        recorded(%{simulated | rule: rule.id}, request, rule.time_factor)

      rule ->
        %{simulated | answer: rule.answer, rule: rule.id}
    end
  end

  defp rest(simulated, request) do
    case Runs.part(simulated.run_id, :rest_answer) do
      {:recorded, time_factor} ->
        recorded(%{simulated | rule: Rules.rest()}, request, time_factor)

      _mocks ->
        answer =
          if Runs.part(simulated.run_id, {:mocks, Rules.rest()}, []) == [], do: :none, else: :mock

        %{simulated | answer: answer, rule: if(answer == :mock, do: Rules.rest())}
    end
  end

  # Looked up here, once for the request: the lookup counts the call's place
  # among those like it (`Simulator.Answers`).
  defp recorded(simulated, request, time_factor) do
    sequence = Runs.part(simulated.run_id, :sequence_header)

    found =
      Answers.find(
        simulated.run_id,
        simulated.source,
        simulated.trace,
        simulated.sent?,
        request,
        sequence
      )

    recorded =
      case found do
        {:ok, %{problem: nil} = answer} -> {:ok, Map.put(answer, :time_factor, time_factor)}
        _miss_or_unusable -> :miss
      end

    %{simulated | answer: :mock, recorded: recorded}
  end

  @impl true
  def dial(%Simulated{} = simulated, method, host, _port, ref) do
    with {:run, %{over_at: nil, tenant_id: tenant_id}} <-
           {:run, Runs.part(simulated.run_id, :head)},
         {:recorded, nil} <- {:recorded, if(simulated.recorded == :miss, do: :miss)},
         :real <- simulated.answer,
         {:run, %{} = rule} <- {:run, rule(simulated)},
         {:write, false} <- {:write, Rules.write?(method) and not rule.allow_writes},
         %{} = allowed <- Hosts.find(Runs.hosts(tenant_id), host) do
      if ref && Runs.take_place(ref, host), do: :ok, else: rate(tenant_id, allowed)
    else
      {:write, true} ->
        {:refuse,
         {:simulation_write,
          "#{method} to #{host} was left out: the rule does not let requests that change something through."}}

      nil ->
        {:refuse,
         {:simulation_host, "#{host} is not a system the simulator may call in this tenant."}}

      {:recorded, :miss} ->
        {:refuse,
         {:simulation_no_recording,
          "The recording has no answer for this call: #{method} to #{host}."}}

      # Over, or so long over that the registry has dropped it, rules and all.
      {:run, _over_or_gone} ->
        {:refuse, {:simulation_over, "The simulation this request belongs to is over."}}

      _mock_or_none ->
        {:refuse, {:simulation_no_answer, "Nothing in the simulation answers this request."}}
    end
  end

  @impl true
  def keep_place(%Simulated{}, host, ref), do: Runs.keep_place(ref, host)

  defp rule(%{run_id: run_id, rule: rule_id}),
    do: run_id |> Runs.part(:rules, []) |> Enum.find(&(&1.id == rule_id))

  defp rate(_tenant_id, %{max_per_second: nil}), do: :ok

  # Counted on the node that owns the host's key, so the rate holds for the
  # whole cluster, and for all runs together.
  defp rate(tenant_id, %{id: id, max_per_second: max}) do
    limit = %{requests: max, per_seconds: 1, burst: 1}

    case Rate.check_owned({tenant_id, "simulator_host", id}, limit) do
      {:refuse, retry_ms, _state} -> {:hold, retry_ms}
      {:ok, _state} -> :ok
    end
  end

  # -- linked requests --------------------------------------------------------

  @impl true
  def link_get(tenant_id, key) do
    with {:ok, place, recorded} <- Links.parse(key),
         {:ok, owner} <- owner(place.run_id, tenant_id) do
      at(owner, :recall_at, [place, recorded])
    else
      _not_a_run_of_the_tenant -> :error
    end
  end

  # In the dry run that finds out what a request makes, `remember` only says
  # so (`Links.declare/4`); any other dry run keeps nothing.
  @impl true
  def link_put(tenant_id, key, value, dry_run?) do
    with {:ok, place, recorded} <- Links.parse(key),
         {:ok, owner} <- owner(place.run_id, tenant_id) do
      cond do
        place.mode == "declare" and is_binary(place.source) ->
          at(owner, :declare, [place.run_id, place.source, place.name, recorded])

        dry_run? or place.mode == "declare" ->
          :ok

        true ->
          args = [place.run_id, place.copy, place.source, place.name, recorded, value]

          with :ok <- at(owner, :remember, args) do
            made = if is_nil(value), do: :made_none, else: :remembered
            count(place.run_id, :link, place.name, [{made, 1}])
            :ok
          end
      end
    else
      _not_a_run_of_the_tenant -> :error
    end
  end

  # The values are kept on the run's node (`Simulator.Links`).
  defp owner(run_id, tenant_id) do
    case Runs.part(run_id, :head) do
      %{tenant_id: ^tenant_id, owner: owner} -> {:ok, owner}
      _another_tenants_or_gone -> :error
    end
  end

  defp at(owner, function, args) when owner == node(), do: apply(Links, function, args)

  defp at(owner, function, args) do
    :erpc.call(owner, Links, function, args, @links_timeout_ms)
  catch
    kind, reason ->
      Logger.warning("[Simulator] #{owner} did not answer for a link: #{inspect({kind, reason})}")
      :error
  end

  @impl true
  def watch_end(%Simulated{run_id: run_id}, pid), do: Runs.watch_end(run_id, pid)

  @impl true
  def unwatch_end(%Simulated{run_id: run_id}, pid), do: Runs.unwatch_end(run_id, pid)

  @impl true
  def prepared(%Simulated{answer: :real, rule: rule_id, run_id: run_id}),
    do: Runs.part(run_id, {:prepared, rule_id})

  def prepared(%Simulated{}), do: nil

  # Asked of the run as it is now: a request in flight when it was stopped
  # reaches nothing more.
  @impl true
  def step_allowed?(%Simulated{run_id: run_id}, pipeline_id, step_id) do
    match?(%{over_at: nil}, Runs.part(run_id, :head)) and
      MapSet.member?(Runs.part(run_id, :allowed_steps, MapSet.new()), "#{pipeline_id}/#{step_id}")
  end

  @impl true
  def held(%Simulated{run_id: run_id, rule: rule_id}, host, ms) do
    count(run_id, :host, {rule_id, host}, [{:held, 1}, {:held_ms, ms}])
  end

  @impl true
  def count(%Simulated{} = simulated, facts) do
    failed? = facts.refused != nil or not facts.completed? or (facts.status || 500) >= 400

    fields =
      [{:calls, 1}, {{:us, Counts.bucket(facts.duration_us)}, 1}] ++
        if(failed?, do: [{:failed, 1}], else: []) ++
        from_recording(simulated) ++
        became(facts)

    key =
      {simulated.row, simulated.sent?, answered_by(simulated, facts), facts.method, facts.host}

    count(simulated.run_id, :call, bounded(simulated.run_id, key), fields)
  end

  # A call answered from the recording, with how long it took then, and
  # whether its place among the calls like it is certain.
  defp from_recording(%{recorded: {:ok, answer}}) do
    [{:recorded, 1}] ++
      if(answer.maybe_mismatched, do: [{:maybe_mismatched, 1}], else: []) ++
      case answer.time_us do
        us when is_integer(us) and us > 0 -> [{{:recorded_us, Counts.bucket(us)}, 1}]
        _none -> []
      end
  end

  defp from_recording(%{recorded: :miss}), do: [{:missed, 1}]
  defp from_recording(_simulated), do: []

  # The status of a refused call is the proxy's own, not an answer.
  defp became(%{refused: nil, status: nil}), do: []
  defp became(%{refused: nil, status: status}), do: [{{:status, status}, 1}]
  defp became(%{refused: reason}), do: [{{:refused, reason}, 1}]

  defp count(run_id, kind, key, fields) do
    case Runs.part(run_id, :head) do
      nil -> :ok
      head -> Counts.add(run_id, Runs.second(head), kind, key, fields)
    end
  end

  # What answered: the rule, a pipeline where no rule did, or nothing.
  defp answered_by(%{rule: nil}, %{refused: nil}), do: "pipeline"
  defp answered_by(%{rule: nil}, _facts), do: "nothing"
  defp answered_by(%{rule: rule_id}, _facts), do: rule_id

  defp bounded(run_id, {row, sent?, rule, _method, _host} = key) do
    if Counts.known?(run_id, key, @max_calls), do: key, else: {row, sent?, rule, "", ""}
  end
end
