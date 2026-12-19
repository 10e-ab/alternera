defmodule Alternera.Intakes.Validations.Reviewed do
  @moduledoc """
  On a move to `:approved`, refuses until the builder's review holds
  (`Intakes.Readiness.reviewed/1`): the same lines the request page's
  Approve waits for, so a client cannot approve what nobody reviewed.
  """

  use Ash.Resource.Validation

  alias Alternera.Intakes.Readiness

  @impl true
  def validate(changeset, _opts, _context) do
    if Ash.Changeset.get_argument(changeset, :to) == :approved do
      case Readiness.reviewed(changeset.data) do
        :ok -> :ok
        {:error, sentence} -> {:error, field: :to, message: sentence}
      end
    else
      :ok
    end
  end
end
