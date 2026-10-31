defmodule AlterneraProxy.Pipelines.CalledPipelines do
  @moduledoc """
  The pipelines the Call steps of recorded executions called, as they are
  now: the ones that still exist, by id, with their current name.

  A Call step records the pipeline it called in its summary
  (`pipeline_id`, `pipeline_name`); the executions views link a Call step's
  row to that pipeline's editor only while it exists. `put_on_executions/2`
  answers that for a page of executions with one read.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Pipeline

  @doc """
  Puts the pipelines the executions' Call steps called that still exist on
  each execution, as `%{pipeline_id => name}`: a `PipelineExecution`'s
  `:called_pipelines` metadata (`Ash.Resource.put_metadata/3`), a plain
  map's `:called_pipelines` key; `called/1` reads either. One read for all
  of them, none when no step called a pipeline. An execution none of whose
  steps called one is left as it is.
  """
  @spec put_on_executions([map()], String.t() | nil) :: [map()]
  def put_on_executions(executions, tenant_id) when is_list(executions) do
    called = Enum.map(executions, &{&1, called_ids(Map.get(&1, :summary))})

    existing =
      called
      |> Enum.flat_map(fn {_execution, ids} -> ids end)
      |> Enum.uniq()
      |> existing_names(tenant_id)

    Enum.map(called, fn
      {execution, []} -> execution
      {execution, ids} -> put_called(execution, Map.take(existing, ids))
    end)
  end

  @doc "What `put_on_executions/2` put on an execution: `%{pipeline_id => name}`."
  @spec called(map()) :: %{String.t() => String.t()}
  def called(%{__metadata__: %{called_pipelines: called}}), do: called
  def called(%{called_pipelines: %{} = called}), do: called
  def called(_execution), do: %{}

  @doc """
  The ids of the pipelines the Call steps in `term` called (an execution
  summary, its steps, a step's nested `calls`), at any depth.
  """
  @spec called_ids(term()) :: [String.t()]
  def called_ids(term), do: term |> collect([]) |> Enum.uniq()

  defp collect(%_{}, acc), do: acc

  defp collect(%{} = map, acc) do
    acc =
      with plugin when plugin in [:call, "call", :for_each, "for_each"] <- detail(map, :plugin),
           %{} = summary <- detail(map, :summary),
           id when is_binary(id) <- detail(summary, :pipeline_id) do
        [id | acc]
      else
        _not_a_call -> acc
      end

    Enum.reduce(map, acc, fn {_key, value}, acc -> collect(value, acc) end)
  end

  defp collect(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect/2)
  defp collect(_other, acc), do: acc

  defp existing_names([], _tenant_id), do: %{}

  defp existing_names(ids, tenant_id) do
    query =
      Pipeline
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id, :name])

    opts = if tenant_id, do: [authorize?: false, tenant: tenant_id], else: [authorize?: false]

    case Ash.read(query, opts) do
      {:ok, pipelines} ->
        Map.new(pipelines, &{to_string(&1.id), &1.name})

      {:error, error} ->
        Logger.error("Failed to read the called pipelines #{inspect(ids)}: #{inspect(error)}")
        %{}
    end
  end

  defp put_called(%{__metadata__: _} = execution, called),
    do: Ash.Resource.put_metadata(execution, :called_pipelines, called)

  defp put_called(execution, called), do: Map.put(execution, :called_pipelines, called)

  defp detail(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
