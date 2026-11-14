defmodule AlterneraProxy.Pipelines.AsyncRunSteps do
  @moduledoc """
  What an Async step's own steps did in a live exchange, read from the run
  it started (`Pipelines.AsyncRun`), for whoever reads that exchange's
  executions (`ExchangeExecutions`): the pipeline flow's As recorded.

  An Async with steps of its own (`Constructs.Async`) runs them in an
  exchange of their own, so the exchange that started it records only the
  start: `outcome: started`, and in the summary `inline: true` and the
  run's `exchange_id`. The run's exchange records an execution of the same
  pipeline, a caller of one Call step (`CallHarness.step_id/0`) whose
  calls are those steps at their stored paths, `<async path>/async/…`.
  `attach/3` puts them on the Async step's entry as its `calls`, as a dry
  run records them (`Runner`'s `async_in_place`), so the flow reads both
  the same way.

  Nothing is read for a step that already holds calls (a dry run), a run
  not recorded (`recorded: false`), a skipped step (no `exchange_id`), or
  a step that started another pipeline: that one is its own pipeline's
  run, opened from the step's Run link. At most `max_runs/0` runs are read
  for one exchange, in one query. A run is found by its exchange id alone,
  minted for that run: an Async inside a pipeline another step called is
  recorded under that pipeline, not the one the exchange's row names. A
  run not found (not yet written, or past its retention) leaves the step
  as recorded; a failed read is logged and does the same.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.CallHarness
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.TrafficQuery

  @max_runs 20

  @doc "How many runs `attach/3` reads for one exchange's executions at most."
  @spec max_runs() :: pos_integer()
  def max_runs, do: @max_runs

  @doc """
  `executions` (one exchange's, as `ExchangeExecutions.load/3` gives
  them) with each inline Async step's run steps as its `calls`, read as
  `actor` in `tenant_id`.
  """
  @spec attach([map()], term(), String.t()) :: [map()]
  def attach(executions, actor, tenant_id) when is_list(executions) do
    wanted =
      executions
      |> Enum.flat_map(&(&1 |> steps() |> starts()))
      |> Enum.uniq()
      |> Enum.take(@max_runs)

    if wanted == [] do
      executions
    else
      found = run_steps(wanted, actor, tenant_id)
      Enum.map(executions, &with_runs(&1, found))
    end
  end

  # The run ids of the inline Async steps among `steps`, at any depth.
  defp starts(steps) do
    Enum.flat_map(steps, fn step ->
      own = if run_id = run_id(step), do: [run_id], else: []
      own ++ starts(calls(step))
    end)
  end

  defp run_id(step) do
    summary = field(step, :summary)

    with "async" <- to_string(field(step, :plugin)),
         [] <- calls(step),
         %{} <- summary,
         true <- field(summary, :inline) == true,
         false <- field(summary, :recorded) == false,
         false <- field(summary, :dry_run) == true,
         id when is_binary(id) and id != "" <- field(summary, :exchange_id) do
      id
    else
      _not_an_inline_run -> nil
    end
  end

  defp with_runs(execution, found) do
    summary = Map.get(execution, :summary) || %{}
    key = if Map.has_key?(summary, :steps), do: :steps, else: "steps"

    if Map.has_key?(summary, key) do
      steps = Enum.map(steps(execution), &with_run(&1, found))
      %{execution | summary: Map.put(summary, key, steps)}
    else
      execution
    end
  end

  defp with_run(step, found) do
    step =
      case calls(step) do
        [] -> step
        inner -> put_field(step, :calls, Enum.map(inner, &with_run(&1, found)))
      end

    with run_id when is_binary(run_id) <- run_id(step),
         [_ | _] = held <- Map.get(found, run_id, []) do
      inside = to_string(field(step, :path)) <> "/async/"
      put_field(step, :calls, Enum.filter(held, &String.starts_with?(path(&1), inside)))
    else
      _none -> step
    end
  end

  # The steps each run's harness Call recorded, what its Async held, by
  # run id: one read of every run's rows, from the oldest run's id floor.
  defp run_steps(run_ids, actor, tenant_id) do
    floor = run_ids |> Enum.map(&TrafficQuery.id_floor_for/1) |> Enum.min()

    query =
      PipelineExecution
      |> Ash.Query.filter(id >= ^floor)
      |> Ash.Query.filter(exchange_id in ^run_ids)

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, rows} ->
        rows
        |> Enum.flat_map(fn row ->
          case harness_calls(row) do
            nil -> []
            held -> [{to_string(row.exchange_id), held}]
          end
        end)
        |> Map.new()

      {:error, error} ->
        Logger.error("Async run steps: the runs #{inspect(run_ids)} not read: #{inspect(error)}")

        %{}
    end
  end

  defp harness_calls(row) do
    case Enum.find(steps(row), &(to_string(field(&1, :id)) == CallHarness.step_id())) do
      nil -> nil
      harness -> calls(harness)
    end
  end

  defp steps(execution) do
    summary = Map.get(execution, :summary) || %{}

    summary
    |> Map.get("steps", Map.get(summary, :steps))
    |> List.wrap()
    |> Enum.filter(&is_map/1)
  end

  defp calls(step), do: step |> field(:calls) |> List.wrap() |> Enum.filter(&is_map/1)

  defp path(step), do: to_string(field(step, :path))

  defp field(map, key) when is_map(map),
    do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp field(_other, _key), do: nil

  # A recorded entry keeps the keys it was read with.
  defp put_field(step, key, value) do
    if Map.has_key?(step, key),
      do: Map.put(step, key, value),
      else: Map.put(step, Atom.to_string(key), value)
  end
end
