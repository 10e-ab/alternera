defmodule ReactiveProxy.RoutingRules.Changes.ValidateConditions do
  @moduledoc """
  Validates the format of routing rule conditions.

  Ensures each condition in the conditions array is a valid Condition struct
  with all required fields properly formatted.
  """
  use Ash.Resource.Change

  alias ReactiveProxy.RoutingRules.Condition

  def change(changeset, _opts, _context) do
    conditions = Ash.Changeset.get_attribute(changeset, :conditions) || []

    case validate_conditions_format(conditions) do
      :ok ->
        changeset

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :conditions, message: message)
    end
  end

  defp validate_conditions_format(conditions) when is_list(conditions) do
    Enum.reduce_while(conditions, :ok, fn condition, _acc ->
      case Condition.changeset(%Condition{}, condition) do
        %{valid?: true} ->
          {:cont, :ok}

        changeset ->
          {:halt, {:error, "Invalid condition: #{format_changeset_errors(changeset)}"}}
      end
    end)
  end

  defp validate_conditions_format(_), do: {:error, "conditions must be a list"}

  defp format_changeset_errors(changeset) do
    Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} -> "#{field} #{message}" end)
  end
end
