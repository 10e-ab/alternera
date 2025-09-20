defmodule ReactiveProxy.RoutingRules.Condition do
  @moduledoc """
  Embedded schema for routing rule conditions.

  Conditions define when a routing rule should be applied based on various
  request attributes like method, headers, query parameters, etc.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :type, :string
    field :field, :string
    field :operator, :string
    field :value, :string
    field :case_sensitive, :boolean, default: false
    field :negate, :boolean, default: false
  end

  @doc """
  Types of conditions that can be evaluated.
  """
  def types do
    [
      "method",
      "path",
      "header",
      "query_param",
      "host",
      "scheme",
      "port",
      "user_agent",
      "content_type",
      "request_size"
    ]
  end

  @doc """
  Operators available for condition evaluation.
  """
  def operators do
    [
      "equals",
      "not_equals",
      "contains",
      "not_contains",
      "starts_with",
      "ends_with",
      "regex_match",
      "exists",
      "not_exists",
      "greater_than",
      "less_than",
      "in_list"
    ]
  end

  def changeset(condition, attrs) do
    condition
    |> cast(attrs, [:type, :field, :operator, :value, :case_sensitive, :negate])
    |> validate_required([:type, :operator])
    |> validate_inclusion(:type, types())
    |> validate_inclusion(:operator, operators())
    |> validate_field_for_type()
    |> validate_value_for_operator()
  end

  defp validate_field_for_type(changeset) do
    type = get_field(changeset, :type)
    field = get_field(changeset, :field)

    case type do
      type when type in ["header", "query_param"] ->
        if is_nil(field) or field == "" do
          add_error(changeset, :field, "is required for #{type} conditions")
        else
          changeset
        end

      _ ->
        changeset
    end
  end

  defp validate_value_for_operator(changeset) do
    operator = get_field(changeset, :operator)
    value = get_field(changeset, :value)

    case operator do
      op when op in ["exists", "not_exists"] ->
        changeset

      _ ->
        if is_nil(value) or value == "" do
          add_error(changeset, :value, "is required for #{operator} operator")
        else
          changeset
        end
    end
  end
end
