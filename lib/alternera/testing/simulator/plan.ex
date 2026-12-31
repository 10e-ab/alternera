defmodule Alternera.Testing.Simulator.Plan do
  @moduledoc """
  Everything a run needs, read once when it starts: the saved requests, the
  pipelines compiled, the mocks and rules as they are now. A change made
  while it goes takes effect in the next run; the allowed hosts are the
  exception and are read again as they change (`Simulator.Registry`).

  What is missing or not permitted is said all at once, so whoever starts the
  run mends it in one go.
  """

  require Ash.Query
  require Logger

  alias Alternera.Licensing
  alias Alternera.Matching
  alias Alternera.Pipelines.PreparedRequest
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Testing.Environment
  alias Alternera.Testing.SavedRequest
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Loader
  alias Alternera.Testing.Simulator.Recording
  alias Alternera.Testing.Simulator.Rules
  alias Alternera.Testing.Test
  alias Alternera.Testing.VariableSubstitutor

  @type row :: %{
          id: String.t(),
          per_second: float(),
          direction: :forward | :reverse,
          reauthorize?: boolean(),
          request: PreparedRequest.request(),
          compiled: map() | nil
        }

  @type t :: %{
          run_id: String.t(),
          simulation_id: String.t(),
          tenant_id: String.t(),
          environment_id: String.t(),
          started_by_id: String.t() | nil,
          duration_s: pos_integer(),
          stop_at_failed_percent: pos_integer(),
          rows: [row()],
          recorded: map() | nil,
          prepares?: boolean(),
          parts: map(),
          setup: map()
        }

  @doc "The plan of a new run of `simulation`, started by `actor`."
  @spec build(struct(), term()) :: {:ok, t()} | {:error, [String.t()]}
  def build(simulation, actor) do
    tenant_id = simulation.tenant_id
    ctx = %{tenant_id: tenant_id, actor: actor}
    sent = Enum.filter(simulation.send_rows, &(Rows.per_second(&1) > 0))
    played? = played?(simulation)
    from_window = if played?, do: Enum.filter(simulation.send_rows, &Rows.recorded?/1), else: []

    used =
      pipeline_ids(
        sent ++
          from_window ++
          simulation.answer_rules ++
          if(played?, do: [%{"pipeline_id" => simulation.rest_pipeline_id}], else: [])
      )

    {environment, e0} = environment(simulation, ctx)
    {requests, e1} = requests(sent, simulation.send_rows, played?, ctx)
    {compiled, e2} = pipelines(used, ctx)
    {mocks, e3} = mocks(simulation, ctx)
    {rows, e4} = rows(sent, requests, compiled, ctx)
    {variables, e5} = variables(simulation.answer_rules ++ from_window, environment, ctx)
    recorded = if played?, do: recorded(simulation, from_window, compiled, variables)
    duration_s = length_s(simulation)

    e6 = recorded_answer_errors(simulation, played?)

    case e0 ++ e1 ++ e2 ++ e3 ++ e4 ++ e5 ++ e6 ++ rate_errors(sent, recorded, duration_s) do
      [] ->
        {:ok,
         %{
           run_id: Uniq.UUID.uuid7(),
           simulation_id: simulation.id,
           tenant_id: tenant_id,
           environment_id: environment.id,
           started_by_id: actor_id(actor),
           duration_s: duration_s,
           stop_at_failed_percent: simulation.stop_at_failed_percent,
           rows: rows,
           recorded: recorded,
           # Whether a pipeline runs for it, which ends with the feature.
           prepares?: compiled != %{},
           parts: simulation |> parts(compiled, mocks) |> Map.put(:variables, variables),
           setup:
             simulation
             |> setup(environment, requests, compiled, mocks)
             |> Map.merge(window_setup(simulation, recorded, duration_s))
         }}

      errors ->
        {:error, Enum.uniq(errors)}
    end
  end

  defp actor_id(%Alternera.Accounts.User{id: id}), do: id
  defp actor_id(_actor), do: nil

  # -- the environment -------------------------------------------------------

  defp environment(%{environment_id: nil}, %{tenant_id: tenant_id}) do
    case Environment.ensure_saved(tenant_id) do
      {:ok, environment} ->
        {environment, []}

      {:error, error} ->
        Logger.error("[Simulator] no Saved environment in #{tenant_id}: #{inspect(error)}")
        {nil, ["The Saved environment could not be read."]}
    end
  end

  defp environment(%{environment_id: id}, ctx) do
    case read(Environment, [id], ctx) do
      %{^id => environment} -> licensed(environment)
      _gone -> {nil, ["The environment the simulation runs in could not be read."]}
    end
  end

  # Without the licence for environments nothing runs in one but Saved
  # (`Proxy.RequestEnvironment`). The run is refused rather than moved to
  # Saved, whose variables may name other systems.
  defp licensed(%{builtin: builtin?, name: name} = environment) do
    if builtin? or Licensing.feature_enabled?(:environments),
      do: {environment, []},
      else:
        {nil,
         ["The licence does not cover environments, so nothing can run in #{name}: choose Saved."]}
  end

  # What a `{{NAME}}` in a rule's condition reads, as in a pipeline's or a
  # mock's: the environment's variables but the secret ones, which a
  # condition would let a request test guesses at.
  defp variables(_rules, nil, _ctx), do: {%{}, []}

  defp variables(rules, environment, ctx) do
    if Enum.any?(rules, &Matching.needs_variables?(Matching.conditions(&1["conditions"]))) do
      case VariableSubstitutor.fetch_variables_with_secrets(ctx.tenant_id, environment.id) do
        {:ok, {values, secret}} -> {Map.drop(values, secret), []}
        :error -> {%{}, ["The variables the rules' conditions use could not be read."]}
      end
    else
      {%{}, []}
    end
  end

  # -- what is sent ----------------------------------------------------------

  # -- the recorded window ---------------------------------------------------

  @doc """
  Whether a run of `simulation` plays its recorded window: its copy is ready
  and something of it would be sent. One with a window that sends nothing of
  it runs as one without: for its own length, with its saved requests.
  """
  @spec played?(struct()) :: boolean()
  def played?(simulation) do
    Recording.ready?(simulation) and
      (simulation.rest_volume > 0 or
         Enum.any?(simulation.send_rows, &(Rows.recorded?(&1) and &1["volume"] > 0)))
  end

  # A recorded answer belongs to a request of the window: with nothing of
  # the window sent there is none, and every call it was to answer would fail.
  defp recorded_answer_errors(_simulation, true), do: []

  defp recorded_answer_errors(simulation, false) do
    rules? = Enum.any?(simulation.answer_rules, &(&1["answer"] == "recorded"))

    cond do
      not rules? and simulation.rest_answer != "recorded" ->
        []

      Recording.ready?(simulation) ->
        [
          "Recorded answers need requests of the recorded window: give a row of recorded requests, or Everything else, a Volume above 0."
        ]

      true ->
        [
          "Recorded answers need a recorded window: copy one, or choose another answer for #{if rules?, do: "the rules that answer from the recording", else: "Everything else"}."
        ]
    end
  end

  # What the run's loader needs (`Simulator.Loader`).
  defp recorded(simulation, from_window, compiled, variables) do
    %{
      rows: Loader.compile(from_window, compiled),
      rest: %{
        id: Loader.rest(),
        volume: simulation.rest_volume * 1.0,
        compiled: compiled[simulation.rest_pipeline_id]
      },
      variables: variables,
      window_us: Recording.window_us(simulation),
      speed: simulation.playback_speed * 1.0,
      repeat: simulation.repeat,
      requests: get_in(simulation.recording, ["requests"]) || 0
    }
  end

  @doc """
  How long a run of `simulation` lasts, in seconds. A window lasts its own
  length, at the playback speed, once for each repeat. Longer than a day it is
  cut, and the run says so.
  """
  @spec length_s(struct()) :: pos_integer()
  def length_s(simulation) do
    if played?(simulation) do
      window_s = Recording.window_us(simulation) / 1_000_000

      (window_s / simulation.playback_speed * simulation.repeat)
      |> ceil()
      |> max(1)
      |> min(Simulation.max_duration_s())
    else
      simulation.duration_seconds
    end
  end

  defp window_setup(_simulation, nil, _duration_s), do: %{}

  defp window_setup(simulation, recorded, duration_s) do
    %{
      "duration_seconds" => duration_s,
      "window" => %{
        "from" => DateTime.to_iso8601(simulation.recorded_from),
        "to" => DateTime.to_iso8601(simulation.recorded_to),
        "requests" => recorded.requests,
        "calls" => get_in(simulation.recording, ["calls"]) || 0,
        "playback_speed" => simulation.playback_speed,
        "repeat" => simulation.repeat,
        "rest_volume" => simulation.rest_volume,
        "rest_answer" => simulation.rest_answer,
        "rest_time_factor" => simulation.rest_time_factor
      }
    }
  end

  # A row at Volume 0 is read too, for its name in the setup. It may be gone.
  defp requests([], _rows, false, _ctx),
    do: {%{}, ["Nothing would be sent: add a request with a Volume above 0."]}

  defp requests(sent, rows, _played?, ctx) do
    ids = rows |> Enum.map(& &1["saved_request_id"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    found = read(SavedRequest, ids, ctx)

    missing =
      if Enum.all?(sent, &is_map_key(found, &1["saved_request_id"])),
        do: [],
        else: ["A saved request the simulation sends is gone: take it out of the list."]

    {found, missing}
  end

  defp rows(sent, requests, compiled, ctx) do
    sent
    |> Enum.filter(&is_map_key(requests, &1["saved_request_id"]))
    |> Enum.map_reduce([], fn row, errors ->
      saved = Map.fetch!(requests, row["saved_request_id"])

      with {:ok, content} <- content(saved),
           :ok <- door(saved, ctx) do
        {%{
           id: row["id"],
           per_second: Rows.per_second(row),
           direction: saved.direction,
           reauthorize?: saved.reauthorize,
           compiled: compiled[row["pipeline_id"]],
           request: %{
             method: saved.method,
             url: content.url,
             headers: for(h <- content.headers, h.enabled, do: {h.name, h.value}),
             body: content.body
           }
         }, errors}
      else
        {:error, message} -> {nil, errors ++ [message]}
      end
    end)
  end

  defp content(saved) do
    case SavedRequest.content(saved) do
      {:ok, content} -> {:ok, content}
      {:error, _logged} -> {:error, "The saved request #{saved.name} could not be read."}
    end
  end

  defp door(saved, _ctx) do
    if ReplayExecutor.listening?(saved.direction),
      do: :ok,
      else:
        {:error,
         "#{saved.name} cannot be sent from this node: it was recorded at #{door_name(saved.direction)}, which this node does not serve. Start the run on a node that does, or save the request again here."}
  end

  defp door_name(:reverse), do: "a reverse site"
  defp door_name(_forward), do: "the forward proxy"

  # The window's part is its average: the most any of its rows sends of a
  # request, times its requests, over the run's length. A burst within it may
  # go above; the connections bound that (`Limits.max_connections/0`).
  defp rate_errors(sent, recorded, duration_s) do
    total =
      (sent |> Enum.map(&Rows.per_second/1) |> Enum.sum()) + window_rate(recorded, duration_s)

    max = Limits.max_per_second()

    if total > max,
      do: [
        "The simulation would send #{ceil(total)} requests a second. " <>
          "One run may send #{max} a second."
      ],
      else: []
  end

  defp window_rate(nil, _duration_s), do: 0.0

  defp window_rate(recorded, duration_s) do
    volume = [recorded.rest | recorded.rows] |> Enum.map(& &1.volume) |> Enum.max()
    recorded.requests * volume * recorded.repeat / duration_s
  end

  # -- the pipelines ---------------------------------------------------------

  defp pipeline_ids(rows),
    do: rows |> Enum.map(& &1["pipeline_id"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

  defp pipelines([], _ctx), do: {%{}, []}

  defp pipelines(ids, ctx) do
    if PreparedRequest.may_prepare?(ctx.actor, ctx.tenant_id) do
      Enum.reduce(ids, {%{}, []}, fn id, {compiled, errors} ->
        case PreparedRequest.compile(id, tenant_id: ctx.tenant_id, actor: ctx.actor) do
          {:ok, ready} -> {Map.put(compiled, id, ready), errors}
          {:error, %{message: message}} -> {compiled, errors ++ [message]}
        end
      end)
    else
      {%{}, [PreparedRequest.not_permitted()]}
    end
  end

  # -- what answers ----------------------------------------------------------

  defp mocks(simulation, ctx) do
    ids =
      (simulation.rest_mock_ids ++ Enum.flat_map(simulation.answer_rules, &(&1["mock_ids"] || [])))
      |> Enum.uniq()

    found = Test |> read(ids, ctx) |> Map.filter(fn {_id, test} -> test.type == :mock end)

    gone =
      if Enum.all?(ids, &is_map_key(found, &1)),
        do: [],
        else: ["A mock the simulation answers with is gone: choose again."]

    # As for ordinary traffic (`Testing.TestMatcher`): it would answer nothing.
    silent =
      for {_id, mock} <- found, mock.conditions in [nil, %{}, []] do
        "The mock #{mock.name} has no conditions, so it answers nothing: give it one."
      end

    {found, gone ++ silent}
  end

  # The parts a door looks up by name (`Registry.part/3`).
  defp parts(simulation, compiled, mocks) do
    rules = Rules.compile(simulation.answer_rules)

    chosen =
      for row <- simulation.answer_rules, row["answer"] == "mock", into: %{} do
        {{:mocks, row["id"]}, in_order(row["mock_ids"], mocks)}
      end

    prepared =
      for row <- simulation.answer_rules,
          row["answer"] == "real",
          ready = compiled[row["pipeline_id"]],
          into: %{} do
        {{:prepared, row["id"]}, ready.prepared}
      end

    %{
      :rules => rules,
      :rest_answer =>
        if(simulation.rest_answer == "recorded",
          do: {:recorded, simulation.rest_time_factor * 1.0},
          else: :mocks
        ),
      :sequence_header => sequence_header(simulation.sequence_header),
      :allowed_steps => MapSet.new(simulation.allowed_steps),
      {:mocks, Rules.rest()} => in_order(simulation.rest_mock_ids, mocks)
    }
    |> Map.merge(chosen)
    |> Map.merge(prepared)
  end

  defp sequence_header(name) when is_binary(name) and name != "",
    do: Alternera.HeaderUtils.entering_name(name)

  defp sequence_header(_none), do: nil

  # As ordinary traffic tries them: by priority, then the oldest.
  defp in_order(ids, mocks) do
    ids
    |> List.wrap()
    |> Enum.uniq()
    |> Enum.map(&Map.fetch!(mocks, &1))
    |> Enum.sort_by(&{&1.priority || 0, DateTime.to_unix(&1.inserted_at, :microsecond)})
  end

  # What the run's page shows of its setup, by name. No content: a saved
  # request's URL and headers may hold secrets.
  defp setup(simulation, environment, requests, compiled, mocks) do
    pipeline_name = fn id -> id && compiled[id] && compiled[id].pipeline.name end
    mock_names = fn ids -> Enum.map(List.wrap(ids), &mocks[&1].name) end

    %{
      "name" => simulation.name,
      "environment" => environment.name,
      "duration_seconds" => simulation.duration_seconds,
      "stop_at_failed_percent" => simulation.stop_at_failed_percent,
      "allowed_steps" => simulation.allowed_steps,
      "sent" =>
        for row <- simulation.send_rows do
          saved = row["saved_request_id"] && requests[row["saved_request_id"]]

          Map.merge(row, %{
            "name" => saved && saved.name,
            "method" => saved && saved.method,
            "pipeline" => pipeline_name.(row["pipeline_id"])
          })
        end,
      "answers" =>
        for row <- simulation.answer_rules do
          Map.merge(row, %{
            "mocks" => mock_names.(row["mock_ids"]),
            "pipeline" => pipeline_name.(row["pipeline_id"])
          })
        end,
      "rest_mocks" => mock_names.(simulation.rest_mock_ids)
    }
  end

  defp read(_resource, [], _ctx), do: %{}

  defp read(resource, ids, ctx) do
    resource
    |> Ash.Query.filter(id in ^ids)
    |> Ash.read(actor: ctx.actor, tenant: ctx.tenant_id)
    |> case do
      {:ok, records} ->
        Map.new(records, &{&1.id, &1})

      {:error, error} ->
        Logger.error("[Simulator] #{inspect(resource)} could not be read: #{inspect(error)}")
        %{}
    end
  end
end
