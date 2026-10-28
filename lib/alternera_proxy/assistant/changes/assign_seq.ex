defmodule AlterneraProxy.Assistant.Changes.AssignSeq do
  @moduledoc """
  Gives a new `Assistant.Message` the next `seq` of its conversation (the
  highest stored `seq` plus one, 1 for the first) unless the caller already
  set one.

  Each conversation has one server process and it appends its rows one at a
  time, so reading the highest `seq` and inserting is not racy in practice.
  The unique `(conversation_id, seq)` index backs that assumption: a second
  writer that broke it gets an error instead of a duplicate position.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias AlterneraProxy.Assistant.Message

  @impl true
  def change(changeset, _opts, _context) do
    with nil <- Ash.Changeset.get_attribute(changeset, :seq),
         conversation_id when not is_nil(conversation_id) <-
           Ash.Changeset.get_attribute(changeset, :conversation_id) do
      Ash.Changeset.force_change_attribute(changeset, :seq, next_seq(conversation_id))
    else
      _ -> changeset
    end
  end

  defp next_seq(conversation_id) do
    case Message
         |> Ash.Query.filter(conversation_id == ^conversation_id)
         |> Ash.aggregate({:max_seq, :max, field: :seq}, authorize?: false) do
      {:ok, %{max_seq: max}} when is_integer(max) -> max + 1
      {:ok, _no_rows} -> 1
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end
end
