defmodule Alternera.Intakes.Changes.NormalizeFields do
  @moduledoc """
  Checks a new version's fields with `Intakes.Form.normalize/1` and stores
  them in their cleaned shape; a problem refuses the version with one error
  per problem, on `fields`.
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Form

  @impl true
  def change(changeset, _opts, _context) do
    case Form.normalize(Ash.Changeset.get_attribute(changeset, :fields)) do
      {:ok, fields} ->
        Ash.Changeset.force_change_attribute(changeset, :fields, fields)

      {:error, messages} ->
        Enum.reduce(messages, changeset, fn message, changeset ->
          Ash.Changeset.add_error(changeset, field: :fields, message: message)
        end)
    end
  end
end
