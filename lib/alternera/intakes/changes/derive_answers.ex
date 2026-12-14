defmodule Alternera.Intakes.Changes.DeriveAnswers do
  @moduledoc """
  Casts the answers to the intake's version's fields (`Answers.cast/2`)
  and derives `search_text` and `system_ids` from the title and answers.

  The fields come from the changeset's context when an earlier change read
  them (`Changes.StartIntake`), otherwise from the version, read here; they
  are left in the context for `Changes.ValidateSubmission`.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.IntakeTypeVersion

  @impl true
  def change(changeset, _opts, _context) do
    case fields(changeset) do
      {:ok, fields} ->
        changeset = Ash.Changeset.put_context(changeset, :intake_fields, fields)

        changeset =
          if Ash.Changeset.changing_attribute?(changeset, :answers) or
               changeset.action_type == :create,
             do:
               Ash.Changeset.force_change_attribute(
                 changeset,
                 :answers,
                 Answers.cast(fields, Ash.Changeset.get_attribute(changeset, :answers))
               ),
             else: changeset

        derive(changeset, fields)

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  @doc false
  def derive(changeset, fields) do
    answers = Ash.Changeset.get_attribute(changeset, :answers) || %{}
    title = Ash.Changeset.get_attribute(changeset, :title)

    changeset
    |> Ash.Changeset.force_change_attribute(:search_text, Answers.search_text(title, answers))
    |> Ash.Changeset.force_change_attribute(
      :system_ids,
      Enum.uniq(Answers.system_ids(fields, answers) ++ listed_system_ids(changeset))
    )
  end

  # The systems the request lists by registry id (`Intake.systems`).
  defp listed_system_ids(changeset) do
    changeset
    |> Ash.Changeset.get_attribute(:systems)
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"id" => id} when is_binary(id) -> [id]
      _ -> []
    end)
  end

  defp fields(changeset) do
    case changeset.context[:intake_fields] do
      fields when is_list(fields) ->
        {:ok, fields}

      _ ->
        case Ash.Changeset.get_attribute(changeset, :intake_type_version_id) do
          nil ->
            {:ok, []}

          id ->
            case Ash.get(IntakeTypeVersion, id, authorize?: false, tenant: changeset.tenant) do
              {:ok, version} ->
                {:ok, version.fields}

              {:error, error} ->
                Logger.error(
                  "Intake: failed to read intake type version #{id}: #{inspect(error)}"
                )

                {:error, error}
            end
        end
    end
  end
end
