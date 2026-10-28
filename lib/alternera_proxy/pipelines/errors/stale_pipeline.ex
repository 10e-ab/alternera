defmodule AlterneraProxy.Pipelines.Errors.StalePipeline do
  @moduledoc """
  Raised by `Pipelines.Validations.ExpectedUpdatedAt` when a pipeline update
  names an `expected_updated_at` the stored pipeline has moved past. Carries
  the pipeline's current `updated_at` (ISO 8601) and `by`, who changed it;
  `field` is `:expected_updated_at`. Renders as JSON:API 409 `stale`.
  """
  use Splode.Error,
    fields: [field: :expected_updated_at, updated_at: nil, by: "someone"],
    class: :invalid

  def message(%{updated_at: updated_at, by: by}) do
    "the pipeline was changed by #{by} at #{updated_at} after you read it"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "stale",
        title: "Stale",
        detail: Exception.message(error),
        source_pointer: "/data/attributes/expected_updated_at",
        meta: %{updated_at: error.updated_at, by: error.by}
      }
    end
  end
end
