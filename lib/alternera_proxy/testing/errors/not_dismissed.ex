defmodule AlterneraProxy.Testing.Errors.NotDismissed do
  @moduledoc """
  Returned by the JSON:API `restore` action of `Testing.TestUpdateCandidate`
  when the candidate is not dismissed: never was, was applied, or somebody
  restored it first (`Review.restore_candidate/2` answers `:not_dismissed`).
  Renders as JSON:API 409 `not_dismissed`.

  With `covered_by_rules?: true` it is the refusal of a candidate that ignore
  rules, or its pipeline test's structure-only comparison, dismissed
  (`Review.restore_candidate/2` answers `:covered_by_rules`): the sweeper
  would dismiss it again, so the rule or the comparison is what to change.
  Renders as 409 `covered_by_rules`.
  """
  use Splode.Error, fields: [candidate_id: nil, covered_by_rules?: false], class: :invalid

  def message(%{candidate_id: id, covered_by_rules?: true}),
    do:
      "update candidate #{id} was dismissed by ignore rules or its test's structure-only " <>
        "comparison, which would dismiss it again; change the rule or the comparison instead"

  def message(%{candidate_id: id}), do: "update candidate #{id} is not dismissed"

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      {code, title} =
        if error.covered_by_rules?,
          do: {"covered_by_rules", "Covered by ignore rules or comparison"},
          else: {"not_dismissed", "Not dismissed"}

      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: code,
        title: title,
        detail: Exception.message(error)
      }
    end
  end
end
