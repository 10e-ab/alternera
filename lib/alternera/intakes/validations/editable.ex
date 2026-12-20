defmodule Alternera.Intakes.Validations.Editable do
  @moduledoc """
  `:edit` writes the answers directly only before the first submit, while
  the whole request is a draft. After it, a change goes into the request's
  draft change and is saved as a version (`Intakes.Versions`), so every
  change after the first submit is kept with who, when and why.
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
           "the request was submitted: change it through its draft change, which is saved as a version"}
  end

  @impl true
  def describe(_opts), do: [message: "the request is not a draft", vars: []]
end
