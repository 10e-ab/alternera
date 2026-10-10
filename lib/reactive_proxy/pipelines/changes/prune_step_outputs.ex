defmodule ReactiveProxy.Pipelines.Changes.PruneStepOutputs do
  @moduledoc """
  Drops, from `step_outputs`, the entries of steps the pipeline no longer
  has: when `on_receive`, `on_send` or `on_error` changes, the entries whose
  step id is not among the ids of the new sections (`Pipelines.Node.ids/1`).
  A write that leaves the sections alone leaves the outputs alone.

  `step_outputs` is not selected by default, so the current map is read in
  a `before_action` only when the sections changed, `FOR UPDATE` inside the
  action's transaction as `Changes.UpdateStepOutput` reads it: a step run
  that saves its output while the sections are being edited waits for this
  update instead of having its entry overwritten by the pruned copy read
  before it. A failure to read it
  never fails the update: it is logged and the outputs stay (a stale entry
  is harmless, the runner only uses entries of steps that exist).
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.StepOutputs

  @sections [:on_receive, :on_send, :on_error]

  @impl true
  def change(changeset, _opts, _context) do
    if Enum.any?(@sections, &Ash.Changeset.changing_attribute?(changeset, &1)) do
      Ash.Changeset.before_action(changeset, &prune/1)
    else
      changeset
    end
  end

  defp prune(changeset) do
    case current(changeset) do
      {:ok, outputs} when map_size(outputs) > 0 ->
        ids = step_ids(changeset)
        pruned = StepOutputs.prune(outputs, ids)

        if map_size(pruned) == map_size(outputs),
          do: changeset,
          else: Ash.Changeset.force_change_attribute(changeset, :step_outputs, pruned)

      {:ok, _empty} ->
        changeset

      {:error, error} ->
        Logger.warning(
          "Pipeline #{inspect(changeset.data.id)}: could not read step_outputs to prune " <>
            "them, left as they are: #{inspect(error)}"
        )

        changeset
    end
  end

  defp step_ids(changeset) do
    Enum.flat_map(@sections, fn section ->
      changeset
      |> Ash.Changeset.get_attribute(section)
      |> List.wrap()
      |> Node.ids()
    end)
  end

  defp current(changeset) do
    id = changeset.data.id

    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :step_outputs])
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(authorize?: false, tenant: changeset.tenant || changeset.data.tenant_id)
    |> case do
      {:ok, %{step_outputs: outputs}} when is_map(outputs) -> {:ok, outputs}
      {:ok, _} -> {:ok, %{}}
      {:error, _} = error -> error
    end
  end
end
