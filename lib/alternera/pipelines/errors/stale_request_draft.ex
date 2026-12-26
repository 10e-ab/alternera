defmodule Alternera.Pipelines.Errors.StaleRequestDraft do
  @moduledoc """
  A save of a request's draft (`Pipelines.RequestDraft`) that names an
  `expected_updated_at` the draft has moved past. Carries the draft's
  current `updated_at` (ISO 8601); `field` is `:expected_updated_at`.
  """
  use Splode.Error, fields: [field: :expected_updated_at, updated_at: nil], class: :invalid

  def message(%{updated_at: updated_at}),
    do: "the draft was changed at #{updated_at} after you read it"
end
