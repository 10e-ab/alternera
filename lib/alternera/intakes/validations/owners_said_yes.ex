defmodule Alternera.Intakes.Validations.OwnersSaidYes do
  @moduledoc """
  On a move to `:approved`, refuses unless the owners of the request's
  systems said yes, or the builder gave a reason to go on without for
  systems that do not require it (`Intakes.Owners.approvable/1`).
  """

  use Ash.Resource.Validation

  alias Alternera.Intakes.Owners

  @impl true
  def validate(changeset, _opts, _context) do
    if Ash.Changeset.get_argument(changeset, :to) == :approved do
      case Owners.approvable(changeset.data) do
        :ok -> :ok
        {:error, sentence} -> {:error, field: :to, message: sentence}
      end
    else
      :ok
    end
  end
end
