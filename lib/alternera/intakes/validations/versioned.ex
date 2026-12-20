defmodule Alternera.Intakes.Validations.Versioned do
  @moduledoc """
  `:apply_version` saves a change as a version only once the request was
  submitted (it has version 1); before that the draft is written directly
  with `:edit`.
  """

  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    if (changeset.data.version || 0) >= 1,
      do: :ok,
      else:
        {:error, field: :version, message: "a draft is changed directly until it is submitted"}
  end

  @impl true
  def describe(_opts), do: [message: "the request has no version yet", vars: []]
end
