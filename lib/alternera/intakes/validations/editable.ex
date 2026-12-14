defmodule Alternera.Intakes.Validations.Editable do
  @moduledoc """
  An intake's title and answers change only in draft and in "needs
  information" (spec 071): after submission an answer changes by moving the
  intake back to "needs information", so the change is in its history.
  """

  use Ash.Resource.Validation

  alias Alternera.Intakes.Flow

  @impl true
  def validate(changeset, _opts, _context) do
    status = changeset.data.status

    if Flow.editable?(status),
      do: :ok,
      else:
        {:error,
         field: :status,
         message:
           "an intake that is #{Flow.label(status)} cannot be edited; move it to Needs information first"}
  end

  @impl true
  def describe(_opts), do: [message: "the intake is not editable in its status", vars: []]
end
