defmodule Alternera.Intakes.Validations.Submittable do
  @moduledoc "Only a draft or an intake that needs information is submitted."

  use Ash.Resource.Validation

  alias Alternera.Intakes.Flow

  @impl true
  def validate(changeset, _opts, _context) do
    status = changeset.data.status

    if Flow.submittable?(status),
      do: :ok,
      else:
        {:error,
         field: :status, message: "an intake that is #{Flow.label(status)} cannot be submitted"}
  end

  @impl true
  def describe(_opts), do: [message: "the intake cannot be submitted in its status", vars: []]
end
