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
    # Alternative field for pattern-based matching (alias for value in some contexts)
    field :pattern, :string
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
      "request_size",
      "client_ip"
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
      "matches",
      "exists",
      "not_exists",
      "greater_than",
      "less_than",
      "in_list"
    ]
  end

  @doc """
  Creates a changeset for condition validation.

  The validation is intentionally minimal to support various condition formats
  used by the routing rule transformer. Only the `type` field is required.

  `negate` inverts the condition in both matchers. `case_sensitive` has no
  reader — every operator has a fixed case behaviour — so `true` is refused
  rather than stored as a promise the engines do not keep.
  """
  def changeset(condition, attrs) do
    # Pre-process attrs to convert non-string values to strings for casting
    attrs = normalize_string_fields(attrs)

    condition
    |> cast(attrs, [:type, :field, :operator, :value, :pattern, :case_sensitive, :negate])
    |> validate_required([:type])
    |> validate_change(:case_sensitive, fn
      :case_sensitive, true ->
        [case_sensitive: "is not supported: each operator has a fixed case behaviour"]

      :case_sensitive, _ ->
        []
    end)
    |> validate_readable_negate(attrs)
  end

  # This changeset validates; it does not write. What reaches the engines is
  # the raw map, and `RoutingRuleMatcher.negated?/1` — the one predicate the
  # interpreted matcher and the compiler both ask — reads only `true` and
  # `"true"`. Ecto's boolean cast is wider than that, so `"negate": "1"`
  # validated here and then matched the opposite of what its author asked
  # for, with nothing to show for it. Refuse the forms the engines will not
  # read rather than accept them and quietly ignore them.
  @readable_negate [nil, true, false, "true", "false"]

  defp validate_readable_negate(changeset, attrs) do
    raw = Map.get(attrs, "negate", Map.get(attrs, :negate))

    if raw in @readable_negate do
      changeset
    else
      add_error(
        changeset,
        :negate,
        "must be true or false (got #{inspect(raw)}): the matchers read the stored value literally"
      )
    end
  end

  # Convert integer/float values to strings for value and pattern fields
  defp normalize_string_fields(attrs) when is_map(attrs) do
    attrs
    |> maybe_stringify("value")
    |> maybe_stringify("pattern")
    |> maybe_stringify(:value)
    |> maybe_stringify(:pattern)
  end

  defp maybe_stringify(attrs, key) do
    case Map.get(attrs, key) do
      value when is_integer(value) or is_float(value) ->
        Map.put(attrs, key, to_string(value))

      _ ->
        attrs
    end
  end
end
