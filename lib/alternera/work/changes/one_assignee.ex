defmodule Alternera.Work.Changes.OneAssignee do
  @moduledoc """
  A task is given to at most one of a user, a person and the assistant:
  setting one clears the others.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    cond do
      Ash.Changeset.get_attribute(changeset, :for_assistant) == true and
          Ash.Changeset.changing_attribute?(changeset, :for_assistant) ->
        clear(changeset, [:assignee_user_id, :assignee_person_id])

      changing_to_value?(changeset, :assignee_user_id) ->
        changeset
        |> clear([:assignee_person_id])
        |> Ash.Changeset.force_change_attribute(:for_assistant, false)

      changing_to_value?(changeset, :assignee_person_id) ->
        changeset
        |> clear([:assignee_user_id])
        |> Ash.Changeset.force_change_attribute(:for_assistant, false)

      true ->
        changeset
    end
  end

  defp changing_to_value?(changeset, field),
    do:
      Ash.Changeset.changing_attribute?(changeset, field) and
        Ash.Changeset.get_attribute(changeset, field) != nil

  defp clear(changeset, fields),
    do: Enum.reduce(fields, changeset, &Ash.Changeset.force_change_attribute(&2, &1, nil))
end
