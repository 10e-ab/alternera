defmodule Alternera.Conversations.Validations.OneSubject do
  @moduledoc "A message or a document is on exactly one of a request, a system or a person."

  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    set =
      Enum.count([:intake_id, :system_id, :person_id], fn field ->
        not is_nil(Ash.Changeset.get_attribute(changeset, field))
      end)

    if set == 1,
      do: :ok,
      else:
        {:error, field: :intake_id, message: "must be on exactly one request, system or person"}
  end
end
