defmodule Alternera.Testing.Validations.PipelineInTenant do
  @moduledoc """
  A `pipeline_id` that names a pipeline of the changeset's tenant (spec 067,
  `Testing.PipelineTestSchedule`, `Testing.SavedRequest`): the foreign key
  alone would take another tenant's pipeline. An absent value is left to the
  resource.
  """

  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.Pipeline

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :pipeline_id) do
      nil -> :ok
      id -> check(id, changeset.tenant)
    end
  end

  defp check(id, tenant) do
    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.exists(tenant: tenant, authorize?: false)
    |> case do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        {:error, field: :pipeline_id, message: "is not a pipeline of this tenant"}

      {:error, error} ->
        Logger.error("[PipelineInTenant] could not read pipeline #{id}: #{inspect(error)}")
        {:error, field: :pipeline_id, message: "could not be checked"}
    end
  end
end
