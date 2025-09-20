defmodule ReactiveProxy.RoutingRules.Transformation do
  @moduledoc """
  Embedded schema for request and response transformations.

  Transformations define how requests and responses should be modified
  when a routing rule is applied.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :type, :string
    field :field, :string
    field :action, :string
    field :value, :string
    field :pattern, :string
    field :replacement, :string
    field :position, :string
  end

  @doc """
  Types of transformations that can be applied.
  """
  def types do
    [
      "header",
      "query_param",
      "path",
      "host",
      "scheme",
      "port",
      "body",
      "method"
    ]
  end

  @doc """
  Actions available for transformations.
  """
  def actions do
    [
      "add",
      "remove",
      "replace",
      "append",
      "prepend",
      "regex_replace"
    ]
  end

  @doc """
  Positions for append/prepend operations.
  """
  def positions do
    [
      "beginning",
      "end"
    ]
  end

  def changeset(transformation, attrs) do
    transformation
    |> cast(attrs, [:type, :field, :action, :value, :pattern, :replacement, :position])
    |> validate_required([:type, :action])
    |> validate_inclusion(:type, types())
    |> validate_inclusion(:action, actions())
    |> validate_inclusion(:position, positions())
    |> validate_field_for_type()
    |> validate_value_for_action()
    |> validate_pattern_for_regex()
  end

  defp validate_field_for_type(changeset) do
    type = get_field(changeset, :type)
    field = get_field(changeset, :field)

    case type do
      type when type in ["header", "query_param"] ->
        if is_nil(field) or field == "" do
          add_error(changeset, :field, "is required for #{type} transformations")
        else
          changeset
        end

      _ ->
        changeset
    end
  end

  defp validate_value_for_action(changeset) do
    action = get_field(changeset, :action)
    value = get_field(changeset, :value)

    case action do
      action when action in ["add", "replace", "append", "prepend"] ->
        if is_nil(value) or value == "" do
          add_error(changeset, :value, "is required for #{action} action")
        else
          changeset
        end

      "remove" ->
        changeset

      _ ->
        changeset
    end
  end

  defp validate_pattern_for_regex(changeset) do
    action = get_field(changeset, :action)
    pattern = get_field(changeset, :pattern)
    replacement = get_field(changeset, :replacement)

    case action do
      "regex_replace" ->
        cond do
          is_nil(pattern) or pattern == "" ->
            add_error(changeset, :pattern, "is required for regex_replace action")

          is_nil(replacement) ->
            add_error(changeset, :replacement, "is required for regex_replace action")

          true ->
            case Regex.compile(pattern) do
              {:ok, _} -> changeset
              {:error, _} -> add_error(changeset, :pattern, "is not a valid regular expression")
            end
        end

      _ ->
        changeset
    end
  end
end
