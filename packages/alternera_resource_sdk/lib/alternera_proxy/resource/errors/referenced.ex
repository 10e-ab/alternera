defmodule AlterneraProxy.Resource.Errors.Referenced do
  @moduledoc """
  A delete refused because other records still reference the record through
  a foreign key (`ON DELETE RESTRICT`). Renders as JSON:API 409 `referenced`.
  `AlterneraProxy.Resource.Changes.RefuseReferencedDelete` turns AshPostgres's
  "would leave records behind" into it.
  """

  use Splode.Error, fields: [:resource], class: :invalid

  def message(_error), do: "the record is still referenced by other records"

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "referenced",
        title: "Referenced",
        detail: Exception.message(error)
      }
    end
  end
end
