defmodule Alternera.Pipelines.Changes.ValidateRequestDraft do
  @moduledoc """
  Refuses a save of a request's draft that a save of its pipeline would
  refuse, with the same errors on the same fields (`Pipelines.Validation`'s
  `check/2`): a draft that is saved is one the pipeline could take. What the
  pipeline's save would only warn about goes in the saved draft's metadata
  as `:warnings`, where an editor reads a pipeline's.
  """
  use Ash.Resource.Change

  require Logger

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Validation

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_transaction(changeset, &check(&1, context.actor))
  end

  defp check(changeset, actor) do
    tenant_id = changeset.data.tenant_id
    pipeline_id = changeset.data.pipeline_id

    # As the system: whether the actor may save is this action's own policy.
    case Ash.get(Pipeline, pipeline_id, tenant: tenant_id, authorize?: false) do
      {:ok, pipeline} ->
        definition =
          changeset |> Ash.Changeset.get_attribute(:definition) |> RequestDraft.attrs()

        case Validation.check(definition, tenant_id: tenant_id, pipeline: pipeline, actor: actor) do
          {:ok, warnings} -> keep_warnings(changeset, warnings)
          {:error, errors} -> Enum.reduce(errors, changeset, &Ash.Changeset.add_error(&2, &1))
        end

      {:error, error} ->
        Logger.error(
          "Request draft #{changeset.data.id}: pipeline #{pipeline_id} not read: #{inspect(error)}"
        )

        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp keep_warnings(changeset, warnings) do
    Ash.Changeset.after_action(changeset, fn _changeset, draft ->
      {:ok, Ash.Resource.put_metadata(draft, :warnings, warnings)}
    end)
  end
end
