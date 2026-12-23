defmodule Alternera.Pipelines.Changes.LinkToTask do
  @moduledoc """
  Hands a save that took a new revision to the module that links it to
  the task it was saved for: on a create, revision 1; on an update, only
  when `Changes.BumpRevision` moved the revision on.

  That module is `Alternera.Work.PipelineChanges`, named in config
  (`:pipeline_saved`, its `record_save/2`) and called at runtime:
  Pipelines sits below Work and may not refer to it. With no module set
  (a build without Work) nothing is linked.

  It runs after the transaction, so the link never holds the save up, and
  a link that fails is logged there without undoing the save.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, pipeline} ->
        with true <- new_revision?(changeset, pipeline),
             module when is_atom(module) and module != nil <-
               Application.get_env(:alternera, :pipeline_saved) do
          actor = get_in(changeset.context, [:private, :actor]) || context.actor
          module.record_save(pipeline, actor)
        end

        {:ok, pipeline}

      _changeset, error ->
        error
    end)
  end

  defp new_revision?(%{action_type: :create}, _pipeline), do: true
  defp new_revision?(changeset, pipeline), do: pipeline.revision != changeset.data.revision
end
