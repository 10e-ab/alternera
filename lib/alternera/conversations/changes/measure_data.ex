defmodule Alternera.Conversations.Changes.MeasureData do
  @moduledoc """
  Sets an uploaded file's `size` from its bytes and refuses one over
  `Document.max_bytes/0`.
  """

  use Ash.Resource.Change

  alias Alternera.Conversations.Document

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :data) do
      data when is_binary(data) and byte_size(data) > 0 ->
        if byte_size(data) > Document.max_bytes() do
          Ash.Changeset.add_error(changeset,
            field: :data,
            message: "is larger than #{div(Document.max_bytes(), 1024 * 1024)} MB"
          )
        else
          Ash.Changeset.force_change_attribute(changeset, :size, byte_size(data))
        end

      _ ->
        if Ash.Changeset.get_attribute(changeset, :kind) == :file,
          do: Ash.Changeset.add_error(changeset, field: :data, message: "is empty"),
          else: changeset
    end
  end
end
