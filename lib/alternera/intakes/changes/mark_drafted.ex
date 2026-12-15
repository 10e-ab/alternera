defmodule Alternera.Intakes.Changes.MarkDrafted do
  @moduledoc """
  Keeps `drafted_fields`, what the assistant wrote and no person has
  changed since (plan 072, "AI first"): an edit by an assistant
  conversation's key adds each answer key and each of `description`,
  `systems`, `flows` and `data_rows` it changed; an edit by anyone else
  takes away what they changed, which is theirs from then on.
  """

  use Ash.Resource.Change

  alias Alternera.Accounts.ApiKey

  @lists ~w(description systems flows data_rows)a

  @impl true
  def change(changeset, _opts, context) do
    changed = changed(changeset)

    if changed == [] do
      changeset
    else
      drafted = Ash.Changeset.get_data(changeset, :drafted_fields) || []

      drafted =
        if assistant?(context.actor),
          do: Enum.uniq(drafted ++ changed),
          else: drafted -- changed

      Ash.Changeset.force_change_attribute(changeset, :drafted_fields, drafted)
    end
  end

  defp changed(changeset) do
    before = Ash.Changeset.get_data(changeset, :answers) || %{}
    after_ = Ash.Changeset.get_attribute(changeset, :answers) || %{}

    answer_keys =
      (Map.keys(before) ++ Map.keys(after_))
      |> Enum.uniq()
      |> Enum.filter(&(Map.get(before, &1) != Map.get(after_, &1)))

    others =
      for field <- @lists,
          Ash.Changeset.changing_attribute?(changeset, field),
          Ash.Changeset.get_data(changeset, field) !=
            Ash.Changeset.get_attribute(changeset, field),
          do: to_string(field)

    answer_keys ++ others
  end

  defp assistant?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))
end
