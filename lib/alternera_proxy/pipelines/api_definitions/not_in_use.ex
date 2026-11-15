defmodule AlterneraProxy.Pipelines.ApiDefinitions.NotInUse do
  @moduledoc """
  Refuses deleting or renaming an API definition that a stored pipeline's
  step names (`ApiDefinitions.StepSettings.used_by/2`), naming the first
  few: the step would fail its preparation, and with it the pipeline's
  traffic. An update that keeps the name passes.
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings

  @shown 5

  @impl true
  def validate(changeset, _opts, _context) do
    %{tenant_id: tenant_id, name: name} = changeset.data

    if changeset.action_type == :destroy or Ash.Changeset.changing_attribute?(changeset, :name) do
      check(
        tenant_id,
        name,
        if(changeset.action_type == :destroy, do: "deleted", else: "renamed")
      )
    else
      :ok
    end
  end

  defp check(tenant_id, name, what) do
    case StepSettings.used_by(tenant_id, name) do
      {:ok, []} ->
        :ok

      {:ok, uses} ->
        {:error,
         field: :name, message: "#{name} cannot be #{what} while it is in use by #{text(uses)}"}

      # Logged by `used_by/2`.
      :error ->
        {:error, field: :name, message: "its uses could not be read; try again"}
    end
  end

  defp text(uses) do
    shown = uses |> Enum.take(@shown) |> Enum.join(", ")

    case length(uses) - @shown do
      more when more > 0 -> "#{shown} and #{more} more"
      _none -> shown
    end
  end
end
