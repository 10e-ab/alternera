defmodule Alternera.Intakes.Changes.StartIntake do
  @moduledoc """
  Pins a new intake to its type's current version (spec 071: new intakes
  use the latest version), refusing an archived type or one with no saved
  version. The version's fields go into the changeset's context for
  `Changes.DeriveAnswers`.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Intakes.IntakeType
  alias Alternera.Intakes.IntakeTypeVersion

  @impl true
  def change(changeset, _opts, _context) do
    type_id = Ash.Changeset.get_attribute(changeset, :intake_type_id)

    with {:ok, %IntakeType{} = type} <- read_type(type_id, changeset.tenant),
         :ok <- active(type),
         {:ok, %IntakeTypeVersion{} = version} <- read_version(type, changeset.tenant) do
      changeset
      |> Ash.Changeset.force_change_attribute(:intake_type_version_id, version.id)
      |> Ash.Changeset.put_context(:intake_fields, version.fields)
    else
      {:error, message} when is_binary(message) ->
        Ash.Changeset.add_error(changeset, field: :intake_type_id, message: message)

      {:error, error} ->
        Logger.error("Intake: failed to read intake type #{inspect(type_id)}: #{inspect(error)}")
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp read_type(nil, _tenant), do: {:error, "choose an intake type"}

  defp read_type(id, tenant) do
    case Ash.get(IntakeType, id, authorize?: false, tenant: tenant, error?: false) do
      {:ok, nil} -> {:error, "is not an intake type of the tenant"}
      other -> other
    end
  end

  defp active(%IntakeType{archived_at: nil}), do: :ok
  defp active(%IntakeType{}), do: {:error, "is archived: no new intakes start from it"}

  defp read_version(%IntakeType{current_version: 0}, _tenant),
    do: {:error, "has no saved form yet"}

  defp read_version(%IntakeType{id: id, current_version: number}, tenant) do
    IntakeTypeVersion
    |> Ash.Query.filter(intake_type_id == ^id and number == ^number)
    |> Ash.read_one(authorize?: false, tenant: tenant)
    |> case do
      {:ok, nil} -> {:error, "has lost its current version"}
      other -> other
    end
  end
end
