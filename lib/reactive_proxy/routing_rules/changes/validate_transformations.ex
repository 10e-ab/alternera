defmodule ReactiveProxy.RoutingRules.Changes.ValidateTransformations do
  @moduledoc """
  Validates the format of routing rule transformations.

  Ensures each transformation in both request_transformations and response_transformations
  arrays is a valid Transformation struct with all required fields properly formatted.
  """
  use Ash.Resource.Change

  alias ReactiveProxy.RoutingRules.Transformation

  def change(changeset, _opts, _context) do
    request_transformations =
      Ash.Changeset.get_attribute(changeset, :request_transformations) || []

    response_transformations =
      Ash.Changeset.get_attribute(changeset, :response_transformations) || []

    with :ok <- validate_transformations_format(request_transformations, "request"),
         :ok <- validate_transformations_format(response_transformations, "response") do
      changeset
    else
      {:error, message} ->
        if String.contains?(message, "request") do
          Ash.Changeset.add_error(changeset, field: :request_transformations, message: message)
        else
          Ash.Changeset.add_error(changeset, field: :response_transformations, message: message)
        end
    end
  end

  defp validate_transformations_format(transformations, type) when is_list(transformations) do
    Enum.reduce_while(transformations, :ok, fn transformation, _acc ->
      case Transformation.changeset(%Transformation{}, transformation) do
        %{valid?: true} ->
          {:cont, :ok}

        changeset ->
          {:halt,
           {:error, "Invalid #{type} transformation: #{format_changeset_errors(changeset)}"}}
      end
    end)
  end

  defp validate_transformations_format(_, type),
    do: {:error, "#{type}_transformations must be a list"}

  defp format_changeset_errors(changeset) do
    Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} -> "#{field} #{message}" end)
  end
end
