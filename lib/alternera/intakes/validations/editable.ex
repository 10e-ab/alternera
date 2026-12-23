defmodule Alternera.Intakes.Validations.Editable do
  @moduledoc """
  `:edit` writes the answers without a history only before the first
  submit, while the whole request is a draft. After it, a change is
  written through `:apply_version` (`Intakes.Versions.write/4`), so every
  change after the first submit is kept with who and when.
  """

  use Ash.Resource.Validation

  alias Alternera.Intakes.Flow

  @impl true
  def validate(changeset, _opts, _context) do
    if Flow.direct?(changeset.data.status),
      do: :ok,
      else:
        {:error,
         field: :status,
         message:
           "the request was submitted: its changes are kept in its history (Intakes.Versions.write/4)"}
  end

  @impl true
  def describe(_opts), do: [message: "the request is not a draft", vars: []]
end
