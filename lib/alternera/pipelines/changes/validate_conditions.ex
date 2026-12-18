defmodule Alternera.Pipelines.Changes.ValidateConditions do
  @moduledoc """
  Validates the format of pipeline conditions.

  Ensures each condition in the conditions array is a valid Condition struct
  with all required fields properly formatted.
  """
  use Ash.Resource.Change

  alias Alternera.HostPattern
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Condition
  alias Alternera.Pipelines.PathParams

  # Validates only what this changeset WRITES. `get_attribute/2` falls back to
  # the stored value, so an update that touches nothing but `enabled` re-ran
  # every pipeline's stored conditions through today's checks — and a pipeline
  # holding a condition written before one of those checks existed (`case_sensitive`,
  # a retired transformation) could then never be disabled, renamed or
  # re-prioritised again, because the refusal had nothing to do with the
  # change being made. What is already stored is the previous write's
  # business; this action answers for its own.
  def change(changeset, _opts, _context) do
    changeset =
      case Ash.Changeset.fetch_change(changeset, :conditions) do
        {:ok, conditions} -> validate(changeset, conditions)
        :error -> changeset
      end

    validate_body_narrowing(changeset)
  end

  defp validate(changeset, conditions) do
    with :ok <- validate_conditions_format(conditions),
         :ok <- validate_one_template(conditions) do
      changeset
    else
      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :conditions, message: message)
    end
  end

  # The values a pipeline reads come from one template (`${path.id}`,
  # `Pipelines.PathParams`); two would each name their own.
  defp validate_one_template(conditions) when is_list(conditions) do
    if Enum.count(conditions, &PathParams.template_condition?/1) > 1,
      do: {:error, "a pipeline takes one template condition, this one has several"},
      else: :ok
  end

  defp validate_one_template(_conditions), do: :ok

  # A pipeline whose head can match every request reads the body of every
  # request with one, when the tenant matches on bodies at all
  # (`Pipelines.BodyMatch`). So a body condition needs something that
  # narrows the head: another condition, or a host pattern naming one host.
  # Checked when this write changes either half, as above.
  defp validate_body_narrowing(changeset) do
    if Ash.Changeset.changing_attribute?(changeset, :conditions) or
         Ash.Changeset.changing_attribute?(changeset, :host_pattern) do
      conditions = Ash.Changeset.get_attribute(changeset, :conditions)
      host_pattern = Ash.Changeset.get_attribute(changeset, :host_pattern)

      if body_only?(conditions) and not single_host?(host_pattern) do
        Ash.Changeset.add_error(changeset,
          field: :conditions,
          message:
            "a body condition needs another condition (method, path, header, query…) or a " <>
              "host pattern naming one host, so the proxy only reads the bodies of requests " <>
              "the pipeline can match"
        )
      else
        changeset
      end
    else
      changeset
    end
  end

  defp body_only?(conditions) when is_list(conditions) do
    {body, other} = Enum.split_with(conditions, &Pipelines.Matcher.body_condition?/1)
    body != [] and other == []
  end

  defp body_only?(_conditions), do: false

  # One host: `HostPattern`'s exact tier (a host, with or without a port).
  defp single_host?(pattern) when is_binary(pattern) do
    case HostPattern.parse(pattern) do
      {:ok, parsed} -> HostPattern.tier(parsed) == :exact
      {:error, _reason} -> false
    end
  end

  defp single_host?(_pattern), do: false

  defp validate_conditions_format(nil), do: :ok

  defp validate_conditions_format(conditions) when is_list(conditions) do
    Enum.reduce_while(conditions, :ok, fn condition, _acc ->
      # `Condition.changeset/2` casts, so a non-map entry would raise out of
      # here instead of answering.
      if is_map(condition) do
        case Condition.changeset(%Condition{}, condition) do
          %{valid?: true} ->
            if upstream_key_exchange?(condition),
              do:
                {:halt,
                 {:error,
                  "Invalid condition: a pipeline is matched before its upstream connection " <>
                    "is made; read the upstream's key exchange in a choice on the response side"}},
              else: {:cont, :ok}

          changeset ->
            {:halt, {:error, "Invalid condition: #{format_changeset_errors(changeset)}"}}
        end
      else
        {:halt, {:error, "Invalid condition: expected an object, got #{inspect(condition)}"}}
      end
    end)
  end

  defp validate_conditions_format(_), do: {:error, "conditions must be a list"}

  defp upstream_key_exchange?(%{} = condition),
    do:
      (condition["type"] || condition[:type]) == "key_exchange" and
        (condition["field"] || condition[:field]) == "upstream"

  defp format_changeset_errors(changeset) do
    Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} -> "#{field} #{message}" end)
  end
end
