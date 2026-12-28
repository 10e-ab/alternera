defmodule Alternera.Pipelines.CalledDrafts do
  @moduledoc """
  Which drafts a pipeline's preview runs in place of the saved pipelines
  it calls (`Pipelines.Preview`'s `:called_drafts`): those it reaches
  through its calls, at any depth, following a draft's calls where there is
  one and the saved pipeline's elsewhere. A pipeline A calling B calling C
  reaches C's draft through B's draft or through the saved B, whichever
  runs.

  A call names its callee by id or by name (`Callers.call_targets/1`: the
  Call steps and the literal `pipeline.call`s of Script steps), resolved
  as the runner resolves it: a draft by id, then by name
  (`CallTargets.draft/2`), then a saved pipeline by id, then by name
  (`CallTargets.fetch/2`). A target nothing resolves (a script builds the
  name at run time, the pipeline is disabled or gone) leads nowhere.

  The Workbench asks it for each open pipeline flow
  (`Workbench.PipelineFlowItem.sync_called_drafts/2`), and a request's
  drafts ask it which of them a send runs (`Intakes.DraftCalls`).

  `main_flows/3` looks the other way: from a pipeline up to the ones a
  request can reach that run it.
  """

  alias Alternera.Pipelines.Callers
  alias Alternera.Pipelines.Private

  @doc """
  The ids of the drafts among `drafts` (pipeline id => pipeline, in the
  form `Callers.call_targets/1` reads) that `caller` (its pipeline as its
  editor holds it, with its `:id`) reaches through its calls, in the order
  they are reached. `saved` are the tenant's saved pipelines a call finds
  (`CallTargets.pipelines/1`). The caller's own draft is never one: its
  preview runs its own version already.
  """
  @spec reachable(map(), %{optional(String.t()) => map()}, [map()]) :: [String.t()]
  def reachable(_caller, drafts, _saved) when map_size(drafts) == 0, do: []

  def reachable(caller, drafts, saved) do
    own = to_string(Map.get(caller, :id))
    walk(Callers.call_targets(caller), MapSet.new([own]), [], drafts, saved)
  end

  @doc """
  The pipelines a request can reach (not private) that run pipeline `id`
  through their calls, at any depth, in the order they are found going up,
  the nearest first. `drafts` and `saved` are as in `reachable/3`, and a
  pipeline with a draft calls what the draft calls. Pipelines that call each
  other in a circle are each looked at once.
  """
  @spec main_flows(String.t(), %{optional(String.t()) => map()}, [map()]) :: [map()]
  def main_flows(id, drafts, saved) do
    pipelines =
      saved
      |> Map.new(&{to_string(Map.get(&1, :id)), &1})
      |> Map.merge(drafts)

    callers =
      for {caller_id, pipeline} <- pipelines,
          target <- Callers.call_targets(pipeline),
          {callee_id, _pipeline, _draft?} <- List.wrap(resolve(target, drafts, saved)),
          reduce: %{} do
        acc -> Map.update(acc, callee_id, [caller_id], &[caller_id | &1])
      end

    [id]
    |> climb(callers, MapSet.new([id]), [])
    |> Enum.map(&Map.fetch!(pipelines, &1))
    |> Enum.reject(&Private.private?/1)
  end

  defp climb([], _callers, _seen, found), do: Enum.reverse(found)

  defp climb([id | rest], callers, seen, found) do
    above =
      callers
      |> Map.get(id, [])
      |> Enum.reject(&MapSet.member?(seen, &1))
      |> Enum.uniq()
      |> Enum.sort()

    climb(
      rest ++ above,
      callers,
      MapSet.union(seen, MapSet.new(above)),
      Enum.reverse(above) ++ found
    )
  end

  defp walk([], _seen, found, _drafts, _saved), do: Enum.reverse(found)

  defp walk([target | rest], seen, found, drafts, saved) do
    case resolve(target, drafts, saved) do
      {id, pipeline, draft?} ->
        if MapSet.member?(seen, id) do
          walk(rest, seen, found, drafts, saved)
        else
          found = if draft?, do: [id | found], else: found
          walk(rest ++ Callers.call_targets(pipeline), MapSet.put(seen, id), found, drafts, saved)
        end

      nil ->
        walk(rest, seen, found, drafts, saved)
    end
  end

  # `{id, pipeline, draft?}` for what a call naming `target` runs, nil for
  # nothing.
  defp resolve(target, drafts, saved) do
    case Map.fetch(drafts, target) do
      {:ok, draft} -> {target, draft, true}
      :error -> by_name(target, drafts) || saved(target, saved)
    end
  end

  defp by_name(target, drafts) do
    Enum.find_value(drafts, fn {id, draft} ->
      if Map.get(draft, :name) == target, do: {id, draft, true}
    end)
  end

  defp saved(target, saved) do
    case Enum.find(saved, &(to_string(Map.get(&1, :id)) == target)) ||
           Enum.find(saved, &(Map.get(&1, :name) == target)) do
      nil -> nil
      pipeline -> {to_string(pipeline.id), pipeline, false}
    end
  end
end
