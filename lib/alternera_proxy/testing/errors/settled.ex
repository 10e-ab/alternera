defmodule AlterneraProxy.Testing.Errors.Settled do
  @moduledoc """
  Returned by the pipeline-test API (spec 067 S11, `Testing.PipelineTestApi`)
  for a staleness update somebody already applied or dismissed
  (`Review` answers `{:already_settled, candidate}`). Renders as JSON:API
  409 `settled`.
  """
  use Splode.Error, fields: [candidate_id: nil], class: :invalid

  def message(%{candidate_id: id}), do: "update #{id} was already applied or dismissed"

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "settled",
        title: "Settled",
        detail: Exception.message(error)
      }
    end
  end
end
