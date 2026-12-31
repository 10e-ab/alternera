defmodule Alternera.Mcp.SimulationTools do
  @moduledoc """
  MCP tools for simulations (`Testing.Simulation`): what each sends and what
  answers it, its runs and their results, the saved requests one can send, and
  what the pages do about them: saving one, starting a run and stopping it.

  Each runs as the key's user under the resources' own policies. A saved
  request is given by its method and host, as on the page: its path, headers
  and body may hold a secret.

  `start_simulation` sends real requests: the assistant's user is asked each
  time (`Assistant.RequestWork.always_asks?/3`), with what it sends in words
  (`Assistant.SimulationCard`). The assistant stops only what its user started.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.ErrorMessage
  alias Alternera.HostPattern
  alias Alternera.Matching
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.RecordRef
  alias Alternera.Testing.Environment
  alias Alternera.Testing.SavedRequest
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Hosts
  alias Alternera.Testing.Simulator.Plan
  alias Alternera.Testing.Simulator.Rules
  alias Alternera.Testing.Test

  @max_runs 50
  @simulation_doc "Id or name"

  json_api do
    type "simulation-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/simulations", :list_simulations
      route :get, "/simulations/:simulation", :get_simulation
      route :post, "/simulations", :save_simulation
      route :post, "/simulations/:simulation/start", :start_simulation
      route :get, "/simulations/:simulation/runs", :list_simulation_runs
      route :get, "/simulation-runs/:run", :get_simulation_run
      route :post, "/simulation-runs/:run/stop", :stop_simulation_run
      route :get, "/saved-requests", :list_saved_requests
    end
  end

  actions do
    action :list_simulations, :map do
      description "The tenant's simulations with their last runs."

      run fn _input, context ->
        with_context(context, "list_simulations", fn tenant_id, actor ->
          opts = [actor: actor, tenant: tenant_id]

          with {:ok, simulations} <- fetch(Simulation, opts),
               {:ok, last} <- last_runs(simulations, opts) do
            {:ok,
             %{
               simulations:
                 for simulation <- Enum.sort_by(simulations, &String.downcase(&1.name)) do
                   simulation
                   |> brief()
                   |> put_some(:last_run, last[simulation.id] && run_line(last[simulation.id]))
                 end
             }}
          end
        end)
      end
    end

    action :get_simulation, :map do
      description "One simulation: what it sends, what answers, and what keeps it from starting."

      argument :simulation, :string do
        description @simulation_doc
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "get_simulation", fn tenant_id, actor ->
          opts = [actor: actor, tenant: tenant_id]

          with {:ok, simulation} <- find(Simulation, input.arguments.simulation, opts),
               do: whole(simulation, opts)
        end)
      end
    end

    action :list_saved_requests, :map do
      description "The requests saved in Replay, which a simulation can send."

      run fn _input, context ->
        with_context(context, "list_saved_requests", fn tenant_id, actor ->
          with {:ok, saved} <- fetch(SavedRequest, actor: actor, tenant: tenant_id) do
            {:ok,
             %{
               saved_requests:
                 for(
                   row <- Enum.sort_by(saved, &String.downcase(&1.name)),
                   do: saved_request(row)
                 )
             }}
          end
        end)
      end
    end

    action :save_simulation, :map do
      description "Create or change a simulation; omitted fields stay."

      argument :simulation, :string, description: "The one to change, id or name; none: a new one"
      argument :name, :string, description: "Its name; a new one needs it"

      argument :runs_for_minutes, :float do
        description "How long a run sends, at most 1440; a recorded window sets its own"
      end

      argument :requests, {:array, :map} do
        description "All saved requests it sends, replacing those it has: [{saved_request: id or name, rate: 5, per: second, minute or hour, volume: 1, pipeline: private pipeline that prepares it}]"
      end

      argument :rules, {:array, :map} do
        description "All answer rules in order, replacing those it has: [{host: pattern, none for any, conditions: as a pipeline's, answer: mock, real or recorded, mocks: [ids or names], pipeline, allow_writes: true lets real take POST, PUT, PATCH, DELETE, time_factor}]"
      end

      argument :everything_else, {:array, :string} do
        description "Mocks (ids or names) for what no rule matches; empty: it fails"
      end

      argument :environment, :string, description: "Environment, id or name; none: Saved"
      argument :stop_at_failed_percent, :integer, description: "1 to 100"

      run fn input, context ->
        with_context(context, "save_simulation", fn tenant_id, actor ->
          args = input.arguments
          opts = [actor: actor, tenant: tenant_id]

          with {:ok, old} <- existing(args[:simulation], opts),
               {:ok, attrs} <- attrs(args, old, opts),
               {:ok, simulation} <- write(old, attrs, opts),
               do: whole(simulation, opts)
        end)
      end
    end

    action :start_simulation, :map do
      description "Start a run of a simulation: it sends real requests."

      argument :simulation, :string do
        description @simulation_doc
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "start_simulation", fn tenant_id, actor ->
          with {:ok, simulation} <-
                 find(Simulation, input.arguments.simulation, actor: actor, tenant: tenant_id),
               {:ok, run} <- start(simulation, actor) do
            {:ok,
             simulation
             |> sends()
             |> Map.merge(%{run: run.id, simulation: simulation.name, status: run.status})}
          end
        end)
      end
    end

    action :stop_simulation_run, :map do
      description "Stop a run at once."

      argument :run, :string do
        description "Run id"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "stop_simulation_run", fn tenant_id, actor ->
          with {:ok, run} <- find_run(input.arguments.run, actor: actor, tenant: tenant_id),
               :ok <- may_stop(run, actor, tenant_id),
               :ok <- stop(run, actor),
               do: {:ok, %{run: run.id, stopped: true}}
        end)
      end
    end

    action :list_simulation_runs, :map do
      description "A simulation's runs, newest first."

      argument :simulation, :string do
        description @simulation_doc
        allow_nil? false
      end

      argument :limit, :integer do
        default 10
        constraints min: 1, max: @max_runs
      end

      run fn input, context ->
        with_context(context, "list_simulation_runs", fn tenant_id, actor ->
          args = input.arguments
          opts = [actor: actor, tenant: tenant_id]

          with {:ok, simulation} <- find(Simulation, args.simulation, opts),
               {:ok, runs} <- runs(simulation.id, args.limit, opts),
               do: {:ok, %{simulation: simulation.name, runs: Enum.map(runs, &run_line/1)}}
        end)
      end
    end

    action :get_simulation_run, :map do
      description "A run's result, per row and per call it led to."

      argument :run, :string do
        description "Run id, or a simulation's id or name for its last run"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "get_simulation_run", fn tenant_id, actor ->
          with {:ok, run} <- find_run(input.arguments.run, actor: actor, tenant: tenant_id),
               do: {:ok, result(run)}
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :list_simulations,
             :get_simulation,
             :list_saved_requests,
             :list_simulation_runs,
             :get_simulation_run
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:save_simulation, :start_simulation, :stop_simulation_run]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # ── reading ───────────────────────────────────────────────────────────

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, Map.get(context, :actor))
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  defp fetch(query, opts) do
    with {:error, error} <- Ash.read(query, opts) do
      Logger.error("[SimulationTools] #{what(query)}s were not read: #{inspect(error)}")
      {:error, "The #{what(query)}s could not be read"}
    end
  end

  defp what(%Ash.Query{resource: resource}), do: what(resource)
  defp what(Simulation), do: "simulation"
  defp what(SimulationRun), do: "simulation run"
  defp what(SavedRequest), do: "saved request"
  defp what(Test), do: "mock"
  defp what(Pipeline), do: "pipeline"
  defp what(Environment), do: "environment"

  defp find(query, value, opts),
    do: with({:ok, rows} <- fetch(query, opts), do: pick(rows, value))

  defp pick([], _value), do: {:error, "There is none yet"}

  defp pick([%resource{} | _] = rows, value) do
    case RecordRef.pick(rows, to_string(value), what(resource)) do
      {:ok, row} -> {:ok, row}
      {:error, {_reason, message}} -> {:error, message}
    end
  end

  defp find_run(value, opts) do
    with {:ok, id} <- Ecto.UUID.cast(value),
         {:ok, [run]} <- fetch(Ash.Query.filter(SimulationRun, id == ^id), opts) do
      {:ok, run}
    else
      {:error, message} -> {:error, message}
      _a_simulation -> last_run(value, opts)
    end
  end

  defp last_run(value, opts) do
    with {:ok, simulation} <- find(Simulation, value, opts),
         {:ok, runs} <- runs(simulation.id, 1, opts) do
      case runs do
        [run] -> {:ok, run}
        [] -> {:error, "#{simulation.name} has not been run"}
      end
    end
  end

  defp runs(simulation_id, limit, opts) do
    SimulationRun
    |> Ash.Query.filter(simulation_id == ^simulation_id)
    |> Ash.Query.sort(started_at: :desc)
    |> Ash.Query.limit(limit)
    |> fetch(opts)
  end

  defp last_runs(simulations, opts) do
    ids = Enum.map(simulations, & &1.id)

    query =
      SimulationRun
      |> Ash.Query.filter(simulation_id in ^ids)
      |> Ash.Query.distinct(:simulation_id)
      |> Ash.Query.distinct_sort(started_at: :desc)
      |> Ash.Query.select([:id, :simulation_id, :status, :stop_reason, :started_at, :totals])

    with {:ok, runs} <- fetch(query, opts), do: {:ok, Map.new(runs, &{&1.simulation_id, &1})}
  end

  # ── a simulation ──────────────────────────────────────────────────────

  defp brief(simulation) do
    simulation
    |> sends()
    |> Map.merge(%{id: simulation.id, name: simulation.name})
    |> put_some(:recorded_window, window(simulation))
  end

  # What a run would send, all rows together.
  defp sends(simulation) do
    seconds = Plan.length_s(simulation)
    saved = simulation.send_rows |> Enum.map(&Rows.per_second/1) |> Enum.sum()

    %{
      runs_for_seconds: seconds,
      requests_per_minute: round_rate(saved * 60),
      requests_in_all: round(saved * seconds)
    }
    |> put_some(:beside_the_recorded_window, Plan.played?(simulation))
  end

  defp round_rate(rate), do: Float.round(rate * 1.0, 2)

  defp window(%{recorded_from: nil}), do: nil

  defp window(simulation) do
    recording = simulation.recording || %{}

    %{
      from: simulation.recorded_from,
      to: simulation.recorded_to,
      status: recording["status"],
      requests: recording["requests"],
      calls: recording["calls"],
      playback_speed: simulation.playback_speed,
      repeat: simulation.repeat,
      volume_of_everything_else: simulation.rest_volume
    }
  end

  defp whole(simulation, opts) do
    with {:ok, saved} <- by_id(SavedRequest, ids(simulation.send_rows, "saved_request_id"), opts),
         {:ok, mocks} <- by_id(Test, mock_ids(simulation), opts),
         {:ok, pipelines} <- by_id(Pipeline, pipeline_ids(simulation), opts) do
      names = %{saved: saved, mocks: mocks, pipelines: pipelines}

      {:ok,
       simulation
       |> brief()
       |> Map.merge(%{
         sent: Enum.map(simulation.send_rows, &sent(&1, names)),
         rules: Enum.map(simulation.answer_rules, &rule(&1, names)),
         everything_else: everything_else(simulation, names),
         stop_at_failed_percent: simulation.stop_at_failed_percent
       })
       |> put_some(:cannot_start, cannot_start(simulation, opts))
       |> put_some(:warnings, warnings(simulation, saved, opts))}
    end
  end

  defp by_id(_resource, [], _opts), do: {:ok, %{}}

  defp by_id(resource, ids, opts) do
    with {:ok, rows} <- fetch(Ash.Query.filter(resource, id in ^ids), opts),
         do: {:ok, Map.new(rows, &{&1.id, &1})}
  end

  defp ids(rows, key), do: rows |> Enum.map(& &1[key]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

  defp mock_ids(simulation),
    do:
      Enum.uniq(
        simulation.rest_mock_ids ++
          Enum.flat_map(simulation.answer_rules, &(&1["mock_ids"] || []))
      )

  defp pipeline_ids(simulation),
    do: ids(simulation.send_rows ++ simulation.answer_rules, "pipeline_id")

  defp sent(%{"kind" => "recorded"} = row, names) do
    %{recorded_requests_to: row["host_pattern"] || "any host", volume: row["volume"]}
    |> put_some(:conditions, row["conditions"])
    |> put_some(:prepared_by, name(names.pipelines, row["pipeline_id"]))
  end

  defp sent(row, names) do
    %{
      saved_request: name(names.saved, row["saved_request_id"]),
      saved_request_id: row["saved_request_id"],
      rate: row["rate"],
      per: row["per"],
      volume: row["volume"]
    }
    |> put_some(:prepared_by, name(names.pipelines, row["pipeline_id"]))
  end

  defp rule(row, names) do
    %{host: row["host_pattern"] || "any host", answer: row["answer"]}
    |> put_some(:conditions, row["conditions"])
    |> put_some(:mocks, Enum.map(row["mock_ids"] || [], &name(names.mocks, &1)))
    |> put_some(:prepared_by, name(names.pipelines, row["pipeline_id"]))
    |> put_some(:allow_writes, row["allow_writes"])
    |> put_some(:time_factor, row["time_factor"])
  end

  defp everything_else(%{rest_answer: "recorded"}, _names), do: "the recorded answers"
  defp everything_else(%{rest_mock_ids: []}, _names), do: "nothing: it fails and is counted"

  defp everything_else(%{rest_mock_ids: ids}, names),
    do: %{mocks: Enum.map(ids, &name(names.mocks, &1))}

  defp name(_known, nil), do: nil
  defp name(known, id), do: if(known[id], do: known[id].name, else: "deleted (#{id})")

  # What `start_simulation` would refuse it for.
  defp cannot_start(simulation, opts) do
    case Plan.build(simulation, opts[:actor]) do
      {:ok, _plan} -> []
      {:error, messages} -> messages
    end
  end

  # What starts and then fails.
  defp warnings(simulation, saved, opts) do
    parsed =
      for row <- simulation.answer_rules,
          {:ok, host} <- [HostPattern.parse(row["host_pattern"])],
          do: {row, host}

    uncovered(simulation, parsed, saved) ++ not_allowed(parsed, opts[:tenant])
  end

  defp uncovered(%{rest_answer: "mock", rest_mock_ids: []} = simulation, parsed, saved) do
    rules = for {row, host} <- parsed, do: {host, Matching.conditions(row["conditions"])}

    sent =
      for row <- simulation.send_rows,
          Rows.per_second(row) > 0,
          %{} = request <- [saved[row["saved_request_id"]]],
          host = host(request),
          do: {host, request.method}

    for %{host: host, method: method} <- Rules.uncovered(rules, sent) do
      what = if method, do: "#{method} to #{host}", else: host
      "No rule covers #{what}, so nothing answers it, unless a pipeline does"
    end
  end

  defp uncovered(_simulation, _parsed, _saved), do: []

  defp not_allowed(parsed, tenant_id) do
    case Enum.filter(parsed, fn {row, _host} -> row["answer"] == "real" end) do
      [] ->
        []

      real ->
        hosts = Hosts.load(tenant_id)

        for {row, host} <- real, Hosts.reach(hosts, host) == :not_allowed do
          "#{row["host_pattern"]} is not an allowed host, so its calls fail. A tenant admin " <>
            "allows it under Simulator in the tenant settings"
        end
    end
  end

  # ── saved requests ────────────────────────────────────────────────────

  defp saved_request(row) do
    %{id: row.id, name: row.name, method: row.method, sent_as: row.mode}
    |> put_some(:host, host(row))
    |> put_some(
      :cannot_be_sent_here,
      not ReplayExecutor.listening?(row.direction) &&
        "recorded at a door this node does not serve"
    )
  end

  defp host(row) do
    case SavedRequest.content(row) do
      {:ok, %{url: url}} -> URI.parse(url).host
      # Logged there.
      {:error, _reason} -> nil
    end
  end

  # ── writing ───────────────────────────────────────────────────────────

  defp existing(blank, _opts) when blank in [nil, ""], do: {:ok, nil}
  defp existing(value, opts), do: find(Simulation, value, opts)

  defp write(nil, attrs, opts),
    do: Simulation |> Ash.Changeset.for_create(:create, attrs, opts) |> written(&Ash.create/1)

  defp write(old, attrs, opts),
    do: old |> Ash.Changeset.for_update(:update, attrs, opts) |> written(&Ash.update/1)

  defp written(changeset, save) do
    with {:error, error} <- save.(changeset) do
      Logger.warning("[SimulationTools] a simulation was not saved: #{inspect(error)}")
      {:error, "Not saved: #{ErrorMessage.human(error)}"}
    end
  end

  # The arguments that were given, as the resource takes them.
  defp attrs(args, old, opts) do
    given = Map.reject(args, fn {_name, value} -> is_nil(value) end)

    with :ok <- named(given, old) do
      Enum.reduce_while(given, {:ok, start_attrs(old, opts)}, fn {name, value}, {:ok, attrs} ->
        case attr(name, value, old, opts) do
          {:ok, attr} -> {:cont, {:ok, Map.merge(attrs, attr)}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)
    end
  end

  defp named(%{name: name}, nil) when name != "", do: :ok
  defp named(_given, nil), do: {:error, "A new simulation needs a name"}
  defp named(_given, _old), do: :ok

  defp start_attrs(nil, opts), do: %{tenant_id: opts[:tenant]}
  defp start_attrs(_old, _opts), do: %{}

  defp attr(:name, name, _old, _opts), do: {:ok, %{name: name}}

  defp attr(:runs_for_minutes, minutes, _old, _opts),
    do: {:ok, %{duration_seconds: round(minutes * 60)}}

  defp attr(:stop_at_failed_percent, percent, _old, _opts),
    do: {:ok, %{stop_at_failed_percent: percent}}

  defp attr(:environment, value, _old, opts) do
    with {:ok, environment} <- find(Environment, value, opts),
         do: {:ok, %{environment_id: environment.id}}
  end

  # The rows of the recorded window stay: they are made on the page.
  defp attr(:requests, rows, old, opts) do
    recorded = if old, do: Enum.filter(old.send_rows, &Rows.recorded?/1), else: []

    with {:ok, saved} <- rows_need(rows, SavedRequest, "saved_request", opts),
         {:ok, pipelines} <- rows_need(rows, Pipeline, "pipeline", opts),
         {:ok, sent} <- each(rows, "Request", &send_row(&1, saved, pipelines)),
         do: {:ok, %{send_rows: sent ++ recorded}}
  end

  defp attr(:rules, rows, _old, opts) do
    with {:ok, mocks} <- mocks(Enum.any?(rows, &(&1["mocks"] not in [nil, []])), opts),
         {:ok, pipelines} <- rows_need(rows, Pipeline, "pipeline", opts),
         {:ok, rules} <- each(rows, "Rule", &rule_row(&1, mocks, pipelines)),
         do: {:ok, %{answer_rules: rules}}
  end

  defp attr(:everything_else, wanted, _old, opts) do
    with {:ok, mocks} <- mocks(wanted != [], opts),
         {:ok, ids} <- pick_ids(mocks, wanted),
         do: {:ok, %{rest_mock_ids: ids, rest_answer: "mock"}}
  end

  defp attr(_other, _value, _old, _opts), do: {:ok, %{}}

  defp mocks(false, _opts), do: {:ok, []}
  defp mocks(true, opts), do: fetch(Ash.Query.filter(Test, type == :mock), opts)

  # Read once for all rows, and only when one names any.
  defp rows_need(rows, resource, key, opts) do
    if Enum.any?(rows, &(&1[key] not in [nil, ""])), do: fetch(resource, opts), else: {:ok, []}
  end

  defp each(rows, what, make) do
    rows
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {row, number}, {:ok, made} ->
      case make.(row) do
        {:ok, row} -> {:cont, {:ok, [row | made]}}
        {:error, message} -> {:halt, {:error, "#{what} #{number}: #{message}"}}
      end
    end)
    |> then(&with {:ok, made} <- &1, do: {:ok, Enum.reverse(made)})
  end

  @send_keys ~w(saved_request rate per volume pipeline)
  @rule_keys ~w(host conditions answer mocks pipeline allow_writes time_factor)

  defp send_row(row, saved, pipelines) do
    with :ok <- known_keys(row, @send_keys),
         :ok <- given(row, ~w(saved_request rate per)),
         {:ok, request} <- pick(saved, row["saved_request"]),
         {:ok, pipeline_id} <- pipeline_id(pipelines, row["pipeline"]) do
      {:ok,
       %{
         "id" => row_id(),
         "saved_request_id" => request.id,
         "rate" => row["rate"],
         "per" => row["per"],
         "volume" => Map.get(row, "volume", 1),
         "pipeline_id" => pipeline_id
       }}
    end
  end

  defp rule_row(row, mocks, pipelines) do
    with :ok <- known_keys(row, @rule_keys),
         {:ok, mock_ids} <- pick_ids(mocks, row["mocks"] || []),
         {:ok, pipeline_id} <- pipeline_id(pipelines, row["pipeline"]) do
      {:ok,
       %{
         "id" => row_id(),
         "host_pattern" => row["host"],
         "conditions" => row["conditions"] || [],
         "answer" => row["answer"],
         "mock_ids" => mock_ids,
         "pipeline_id" => pipeline_id,
         "allow_writes" => Map.get(row, "allow_writes", false),
         "time_factor" => row["time_factor"]
       }}
    end
  end

  # A misspelt key would otherwise be left out without a word.
  defp known_keys(row, known) do
    case Map.keys(row) -- known do
      [] ->
        :ok

      other ->
        {:error, "#{Enum.join(other, ", ")} is not taken: it has #{Enum.join(known, ", ")}"}
    end
  end

  # A rate is the user's to say, never made up here.
  defp given(row, keys) do
    case Enum.filter(keys, &(row[&1] in [nil, ""])) do
      [] -> :ok
      missing -> {:error, "needs #{Enum.join(missing, ", ")}"}
    end
  end

  defp row_id, do: 6 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  defp pipeline_id(_pipelines, blank) when blank in [nil, ""], do: {:ok, nil}

  defp pipeline_id(pipelines, value),
    do: with({:ok, pipeline} <- pick(pipelines, value), do: {:ok, pipeline.id})

  defp pick_ids(rows, wanted) do
    Enum.reduce_while(wanted, {:ok, []}, fn value, {:ok, ids} ->
      case pick(rows, value) do
        {:ok, row} -> {:cont, {:ok, ids ++ [row.id]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  # ── running ───────────────────────────────────────────────────────────

  defp start(simulation, actor) do
    with {:error, messages} <- Simulator.start(simulation, actor) do
      message = Enum.join(messages, " ")
      Logger.warning("[SimulationTools] #{simulation.id} was not started: #{message}")
      {:error, "Not started. #{message}"}
    end
  end

  defp may_stop(run, actor, tenant_id) do
    with {:ok, simulation} <-
           Ash.get(Simulation, run.simulation_id, actor: actor, tenant: tenant_id),
         {:change, true} <-
           {:change, Ash.can?({simulation, :update}, actor, tenant: tenant_id)},
         {:own, true} <- {:own, own?(run, actor)} do
      :ok
    else
      {:change, false} ->
        {:error, "You may not stop runs in this tenant"}

      {:own, false} ->
        {:error, "Someone else started this run. It is stopped on its own page"}

      {:error, error} ->
        Logger.error("[SimulationTools] run #{run.id} was not stopped: #{inspect(error)}")
        {:error, "The run's simulation could not be read"}
    end
  end

  # The assistant is not asked for a card here, so it stops its user's alone.
  defp own?(run, actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) -> run.started_by_id == Map.get(actor, :id)
      _another_key -> true
    end
  end

  defp stop(run, actor) do
    by = Map.get(actor, :name) || "an API client"

    with {:error, :not_running} <- Simulator.stop(run, by) do
      Logger.warning("[SimulationTools] run #{run.id} was not stopped: it is over")
      {:error, "The run is over already: it #{run.status}"}
    end
  end

  # ── a run ─────────────────────────────────────────────────────────────

  @counts ~w(sent failed failed_unsent not_sent skipped after_failed left_out)

  defp run_line(run) do
    totals = run.totals || %{}

    %{
      id: run.id,
      status: run.status,
      started_at: run.started_at,
      sent: totals["sent"] || 0,
      failed: totals["failed"] || 0
    }
    |> put_some(:why_it_ended, run.stop_reason)
  end

  defp result(run) do
    totals = run.totals || %{}
    setup = run.setup || %{}
    named = Map.new(setup["sent"] || [], &{&1["id"], &1})
    answers = answer_names(setup)

    run
    |> run_line()
    |> Map.merge(%{
      simulation: setup["name"],
      simulation_id: run.simulation_id,
      environment: setup["environment"],
      rows: Enum.map(totals["rows"] || [], &result_row(&1, named[&1["id"]] || %{}, answers))
    })
    |> put_some(:finished_at, run.finished_at)
    |> Map.merge(counts(totals))
    |> put_some(:values_passed_between_requests, totals["links"])
  end

  defp counts(counted),
    do: Map.filter(counted, fn {key, n} -> key in @counts and n not in [0, nil] end)

  defp result_row(row, named, answers) do
    %{row: named["name"] || row_name(row["id"], named), sent: row["sent"], failed: row["failed"]}
    |> Map.merge(counts(row))
    |> put_some(:method, named["method"])
    |> put_some(:prepared_by, named["pipeline"])
    |> put_some(:statuses, some(row["statuses"]))
    |> put_some(:problems, some(row["problems"]))
    |> put_some(:after_problems, some(row["after_problems"]))
    |> put_some(:p50_ms, row["p50_ms"])
    |> put_some(:p95_ms, row["p95_ms"])
    |> put_some(:answered, calls(row["sent_to"], answers))
    |> put_some(:led_to, calls(row["led_to"], answers))
  end

  defp row_name("rest", _named), do: "Everything else in the recorded window"
  defp row_name(_id, named), do: "Recorded requests to #{named["host_pattern"] || "any host"}"

  defp calls(calls, answers) do
    for call <- calls || [] do
      %{
        method: call["method"],
        host: call["host"],
        answered_by: Map.get(answers, call["answered_by"], call["answered_by"]),
        calls: call["calls"],
        failed: call["failed"]
      }
      |> put_some(:statuses, some(call["statuses"]))
      |> put_some(:refused, some(call["refused"]))
      |> put_some(:no_recorded_answer, call["missed"] not in [0, nil] && call["missed"])
    end
  end

  defp some(map) when map == %{}, do: nil
  defp some(value), do: value

  # What the counts call a rule by, in words.
  defp answer_names(setup) do
    rules = Map.new(setup["answers"] || [], &{&1["id"], answered(&1)})

    rest =
      case setup do
        %{"window" => %{"rest_answer" => "recorded"}} -> "recorded answer"
        %{"rest_mocks" => [_ | _] = names} -> "mock #{Enum.join(names, ", ")}"
        _none -> "nothing"
      end

    Map.put(rules, Rules.rest(), rest)
  end

  defp answered(%{"answer" => "mock"} = rule), do: "mock #{Enum.join(rule["mocks"] || [], ", ")}"
  defp answered(%{"answer" => "recorded"}), do: "recorded answer"
  defp answered(_real), do: "real system"

  defp put_some(map, _key, value) when value in [nil, false, []], do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)
end
