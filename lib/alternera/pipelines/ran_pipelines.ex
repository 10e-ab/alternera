defmodule Alternera.Pipelines.RanPipelines do
  @moduledoc """
  The pipelines that ran on one exchange as they called each other, read off
  the executions of the pipelines the request went through
  (`ExchangeExecutions.load/3`, which leaves a called pipeline's own row out).

  A call records what it called under the step that made it
  (`RecordedCalls`), so the nesting is what happened and nothing is worked
  out from the pipelines as they are now. The calls one pipeline made to
  another in one place are one entry, whichever steps made them. The steps of
  an inline scope are the holding pipeline's own (`CalledExecutions`). An Async
  step's run is an exchange of its own and is not in the list.
  """

  alias Alternera.Pipelines.CalledPipelines
  alias Alternera.Pipelines.DeletedNames
  alias Alternera.Pipelines.ExchangeExecutions
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.RecordedCalls

  @type ran :: %{
          id: String.t(),
          name: String.t(),
          draft?: boolean(),
          called: [ran()]
        }

  @doc "The pipelines `executions` went through, in the order they ran, each with those it called."
  @spec tree([map()]) :: [ran()]
  def tree(executions) do
    for execution <- ExchangeExecutions.in_chain_order(executions) do
      steps =
        execution
        |> Map.get(:summary)
        |> field(:steps)
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.map(&RecordedCalls.fold_phases/1)

      %{
        id: to_string(execution.pipeline_id),
        name: name(execution),
        draft?: PipelineExecution.draft_run?(execution),
        called: called(steps, CalledPipelines.called(execution))
      }
    end
  end

  @doc "How many entries `tree/1` holds, called ones too."
  @spec count([ran()]) :: non_neg_integer()
  def count(tree), do: Enum.sum_by(tree, &(1 + count(&1.called)))

  defp called(steps, names) do
    entries = Enum.flat_map(steps, &calls/1)
    grouped = Enum.group_by(entries, &ran_as/1)

    # In the order each was first called.
    entries
    |> Enum.map(&ran_as/1)
    |> Enum.uniq()
    |> Enum.map(fn {id, draft?} = ran_as ->
      [first | _] = entries = Map.fetch!(grouped, ran_as)

      %{
        id: id,
        name: names[id] || first |> field(:summary) |> field(:pipeline_name) || id,
        draft?: draft?,
        called: entries |> Enum.flat_map(&RecordedCalls.nested/1) |> called(names)
      }
    end)
  end

  # The calls `entry` holds that its own pipeline made: a loop's and a
  # script's entry hold theirs one level down.
  defp calls(entry) do
    if RecordedCalls.call?(entry) and RecordedCalls.callee_id(entry) != nil and
         not inline?(entry) and not loop?(entry),
       do: [entry],
       else: entry |> RecordedCalls.nested() |> Enum.flat_map(&calls/1)
  end

  defp ran_as(entry), do: {RecordedCalls.callee_id(entry), draft?(entry)}

  defp draft?(entry), do: entry |> field(:summary) |> field(:draft_run) == true
  defp inline?(entry), do: entry |> field(:summary) |> field(:inline) == true

  defp loop?(entry) do
    to_string(field(entry, :plugin)) == "for_each" and
      entry |> field(:summary) |> field(:item) |> is_nil()
  end

  defp name(%{pipeline: %{name: name}}) when is_binary(name), do: name

  defp name(execution),
    do: DeletedNames.deleted_name(execution) || to_string(execution.pipeline_id)

  defp field(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_other, _key), do: nil
end
