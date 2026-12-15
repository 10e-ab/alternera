defmodule Alternera.Intakes.Changes.ValidateSubmission do
  @moduledoc """
  What submitting adds to a draft save (spec 071, FR-007): every required
  shown field answered and every limit kept (`Answers.validate/2`). The
  answers of hidden fields are dropped. Each problem is an error on
  `answers` whose `path` is the field's key, so a form marks the field.
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Changes.DeriveAnswers
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def change(changeset, _opts, _context) do
    fields = changeset.context[:intake_fields] || []
    answers = Ash.Changeset.get_attribute(changeset, :answers) || %{}

    case Answers.validate(fields, answers) do
      {:ok, answers} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:answers, answers)
        |> DeriveAnswers.derive(fields)

      {:error, errors} ->
        labels = Map.new(fields, &{&1["key"], &1["label"]})

        Enum.reduce(errors, changeset, fn {key, message}, changeset ->
          Ash.Changeset.add_error(
            changeset,
            InvalidAttribute.exception(
              field: :answers,
              path: [key],
              message: "#{Map.get(labels, key, key)} #{message}"
            )
          )
        end)
    end
  end
end
