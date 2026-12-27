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
  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.Simulator.Limits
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
          parts: map(),
          setup: map()
        }

  @doc "The plan of a new run of `simulation`, started by `actor`."
  @spec build(struct(), term()) :: {:ok, t()} | {:error, [String.t()]}
  def build(simulation, actor) do
    tenant_id = simulation.tenant_id
    ctx = %{tenant_id: tenant_id, actor: actor}
    sent = Enum.filter(simulation.send_rows, &(Rows.per_second(&1) > 0))
    used = pipeline_ids(sent ++ simulation.answer_rules)

    {environment, e0} = environment(simulation, ctx)
    {requests, e1} = requests(sent, simulation.send_rows, ctx)
    {compiled, e2} = pipelines(used, ctx)
    {mocks, e3} = mocks(simulation, ctx)
    {rows, e4} = rows(sent, requests, compiled, ctx)
    {variables, e5} = variables(simulation.answer_rules, environment, ctx)

    case e0 ++ e1 ++ e2 ++ e3 ++ e4 ++ e5 ++ rate_errors(sent) do
      [] ->
        {:ok,
         %{
           run_id: Uniq.UUID.uuid7(),
           simulation_id: simulation.id,
           tenant_id: tenant_id,
           environment_id: environment.id,
           started_by_id: actor_id(actor),
           duration_s: simulation.duration_seconds,
           stop_at_failed_percent: simulation.stop_at_failed_percent,
           rows: rows,
           parts: simulation |> parts(compiled, mocks) |> Map.put(:variables, variables),
           setup: setup(simulation, environment, requests, compiled, mocks)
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

  # A row at Volume 0 is read too, for its name in the setup. It may be gone.
  defp requests([], _rows, _ctx),
    do: {%{}, ["Nothing would be sent: add a request with a Volume above 0."]}

  defp requests(sent, rows, ctx) do
    found = read(SavedRequest, rows |> Enum.map(& &1["saved_request_id"]) |> Enum.uniq(), ctx)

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
        {:error, "#{saved.name} cannot be sent from here: this node does not listen at its door."}
  end

  defp rate_errors(sent) do
    total = sent |> Enum.map(&Rows.per_second/1) |> Enum.sum()
    max = Limits.max_per_second()

    if total > max,
      do: [
        "The simulation would send #{ceil(total)} requests a second. " <>
          "One run may send #{max} a second."
      ],
      else: []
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
      :allowed_steps => MapSet.new(simulation.allowed_steps),
      {:mocks, Rules.rest()} => in_order(simulation.rest_mock_ids, mocks)
    }
    |> Map.merge(chosen)
    |> Map.merge(prepared)
  end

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
          saved = requests[row["saved_request_id"]]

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
