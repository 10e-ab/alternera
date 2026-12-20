defmodule Alternera.Conversations.Validations.SameThread do
  @moduledoc """
  A reply answers a message of its own thread: one on the same request,
  system or person, about the same task (or both about none), that is not
  itself a reply, so a thread stays one level deep.

  Whether a task belongs to the message's subject is the task's to say:
  `Alternera.Work.Tasks` checks it where a comment is written, as this
  domain does not reach into Work.
  """

  use Ash.Resource.Validation

  require Logger

  alias Alternera.Conversations.Message

  @subject_fields [:intake_id, :system_id, :person_id, :task_id]

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :reply_to_id) do
      nil -> :ok
      id -> check(changeset, id)
    end
  end

  defp check(changeset, id) do
    case Ash.get(Message, id,
           tenant: changeset.tenant,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, nil} ->
        refuse("is no message here")

      {:ok, %{reply_to_id: parent}} when not is_nil(parent) ->
        refuse("is itself a reply: answer the message it replies to")

      {:ok, parent} ->
        if Enum.all?(
             @subject_fields,
             &(Map.get(parent, &1) == Ash.Changeset.get_attribute(changeset, &1))
           ),
           do: :ok,
           else: refuse("is on another conversation or task")

      {:error, error} ->
        Logger.error(
          "Conversations: failed to read the message #{id} a reply answers: #{inspect(error)}"
        )

        refuse("could not be read")
    end
  end

  defp refuse(why),
    do: {:error, field: :reply_to_id, message: "the message it replies to " <> why}
end
