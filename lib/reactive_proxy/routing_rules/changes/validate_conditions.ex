defmodule ReactiveProxy.RoutingRules.Changes.ValidateConditions do
  @moduledoc """
  Validates the format of routing rule conditions.

  Ensures each condition in the conditions array is a valid Condition struct
  with all required fields properly formatted.
  """
  use Ash.Resource.Change

  alias ReactiveProxy.RoutingRules.Condition

  # Validates only what this changeset WRITES. `get_attribute/2` falls back to
  # the stored value, so an update that touches nothing but `enabled` re-ran
  # every rule's stored conditions through today's rules — and a rule holding
  # a condition written before one of those rules existed (`case_sensitive`,
  # a retired transformation) could then never be disabled, renamed or
  # re-prioritised again, because the refusal had nothing to do with the
  # change being made. What is already stored is the previous write's
  # business; this action answers for its own.
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :conditions) do
      {:ok, conditions} -> validate(changeset, conditions)
      :error -> changeset
    end
  end

  defp validate(changeset, conditions) do
    case validate_conditions_format(conditions) do
      :ok ->
        changeset

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :conditions, message: message)
    end
  end

  defp validate_conditions_format(nil), do: :ok

  defp validate_conditions_format(conditions) when is_list(conditions) do
    Enum.reduce_while(conditions, :ok, fn condition, _acc ->
      # `Condition.changeset/2` casts, so a non-map entry would raise out of
      # here instead of answering.
      if is_map(condition) do
        case Condition.changeset(%Condition{}, condition) do
          %{valid?: true} ->
            {:cont, :ok}

          changeset ->
            {:halt, {:error, "Invalid condition: #{format_changeset_errors(changeset)}"}}
        end
      else
        {:halt, {:error, "Invalid condition: expected an object, got #{inspect(condition)}"}}
      end
    end)
  end

  defp validate_conditions_format(_), do: {:error, "conditions must be a list"}

  defp format_changeset_errors(changeset) do
    Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} -> "#{field} #{message}" end)
  end
end
