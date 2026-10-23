defmodule ReactiveProxy.Testing.Errors.NotDismissed do
  @moduledoc """
  Returned by the JSON:API `restore` action of `Testing.TestUpdateCandidate`
  when the candidate is not dismissed: never was, was applied, or somebody
  restored it first (`Review.restore_candidate/2` answers `:not_dismissed`).
  Renders as JSON:API 409 `not_dismissed`.
  """
  use Splode.Error, fields: [candidate_id: nil], class: :invalid

  def message(%{candidate_id: id}), do: "update candidate #{id} is not dismissed"

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "not_dismissed",
        title: "Not dismissed",
        detail: Exception.message(error)
      }
    end
  end
end
