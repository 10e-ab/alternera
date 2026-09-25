defmodule ReactiveProxy.Search.FieldOps do
  @moduledoc """
  The generic condition primitives a `ReactiveProxy.Search.FieldCatalogue`
  composes: one function per field shape (uuid, string, enum, numeric,
  boolean), each taking the operator, value and NOT flag the advanced
  builder hands `apply_condition/5`, plus the value parsers they share.

  Nothing here knows a resource. A catalogue picks the primitive for a
  field and names the attribute; anything resource-specific — a
  relationship walk, a jsonb column, a field that spans two attributes —
  lives in the catalogue itself.

  Every primitive returns the query unchanged for an operator it does not
  handle, the same rule a catalogue's own handlers follow.
  """

  import Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Search.QueryBuilder

  @doc """
  Whether a condition is negated once the operator and the row's NOT toggle
  are both counted. The builder can negate twice: a `not_*` operator and
  the NOT toggle cancel each other out.
  """
  @spec negated?(String.t(), boolean()) :: boolean()
  def negated?(operator, negate), do: operator in ["not_contains", "not_eq"] != negate

  @doc """
  A condition on a uuid attribute. `contains` matches the id cast to text
  with ILIKE, so a pasted fragment finds its row; `eq` compares the id.

  The negative forms keep the rows whose column is NULL: `NULL != x` and
  `NOT (NULL ILIKE p)` are NULL in SQL, not true, so without the guard
  "reverse site id is not X" would drop every forward exchange, which has
  no site at all.
  """
  def apply_uuid_field(query, field, operator, value, negate) do
    pattern = "%#{QueryBuilder.escape_like_pattern(value)}%"

    case {operator, negated?(operator, negate)} do
      {op, false} when op in ["contains", "not_contains"] ->
        filter(query, fragment("CAST(? AS TEXT) ILIKE ?", ^Ash.Expr.ref(field), ^pattern))

      {op, true} when op in ["contains", "not_contains"] ->
        filter(
          query,
          is_nil(^Ash.Expr.ref(field)) or
            not fragment("CAST(? AS TEXT) ILIKE ?", ^Ash.Expr.ref(field), ^pattern)
        )

      {op, false} when op in ["eq", "not_eq"] ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {op, true} when op in ["eq", "not_eq"] ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) != ^value)

      _ ->
        query
    end
  end

  @doc """
  A condition on a string attribute: `contains` is an escaped ILIKE, `eq`
  an exact comparison. The negative forms keep NULL rows, for the reason
  given on `apply_uuid_field/5`: an exchange with no ALPN token is not "h2".
  """
  def apply_string_field(query, field, operator, value, negate) do
    pattern = "%#{QueryBuilder.escape_like_pattern(value)}%"

    case {operator, negated?(operator, negate)} do
      {op, false} when op in ["contains", "not_contains"] ->
        filter(query, ilike(^Ash.Expr.ref(field), ^pattern))

      {op, true} when op in ["contains", "not_contains"] ->
        filter(
          query,
          is_nil(^Ash.Expr.ref(field)) or not ilike(^Ash.Expr.ref(field), ^pattern)
        )

      {op, false} when op in ["eq", "not_eq"] ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {op, true} when op in ["eq", "not_eq"] ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) != ^value)

      _ ->
        query
    end
  end

  @doc """
  A condition on an enum-like attribute: `eq` compares one value, `in`
  takes a list or a comma-separated string (see `parse_list_value/1`).
  """
  def apply_enum_field(query, field, operator, value, negate) do
    case {operator, negate} do
      {"eq", false} ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {"eq", true} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

      {"not_eq", _} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

      {"in", false} ->
        values = parse_list_value(value)
        filter(query, ^Ash.Expr.ref(field) in ^values)

      {"in", true} ->
        values = parse_list_value(value)
        filter(query, ^Ash.Expr.ref(field) not in ^values)

      {"not_in", _} ->
        values = parse_list_value(value)
        filter(query, ^Ash.Expr.ref(field) not in ^values)

      _ ->
        query
    end
  end

  @doc """
  A condition on an integer attribute with equality, list and comparison
  operators. Values are parsed with `parse_integer/1`, which raises on
  anything that is not a whole number.
  """
  def apply_numeric_field(query, field, operator, value, negate) do
    case {operator, negate} do
      {"eq", false} ->
        code = parse_integer(value)
        filter(query, ^Ash.Expr.ref(field) == ^code)

      {"eq", true} ->
        code = parse_integer(value)
        filter(query, ^Ash.Expr.ref(field) != ^code)

      {"not_eq", _} ->
        code = parse_integer(value)
        filter(query, ^Ash.Expr.ref(field) != ^code)

      {"in", false} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)
        filter(query, ^Ash.Expr.ref(field) in ^codes)

      {"in", true} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)
        filter(query, ^Ash.Expr.ref(field) not in ^codes)

      {"not_in", _} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)
        filter(query, ^Ash.Expr.ref(field) not in ^codes)

      {op, _} when op in ["gt", "gte", "lt", "lte"] ->
        apply_numeric_comparison(query, field, op, value)

      _ ->
        query
    end
  end

  @doc """
  A comparison on an integer attribute. Takes no NOT flag: the callers that
  use it directly (sizes, durations) ignore the row's toggle, so a caller
  that honours it flips the operator itself.
  """
  def apply_numeric_comparison(query, field, operator, value) do
    num = parse_integer(value)

    case operator do
      "eq" -> filter(query, ^Ash.Expr.ref(field) == ^num)
      "not_eq" -> filter(query, ^Ash.Expr.ref(field) != ^num)
      "gt" -> filter(query, ^Ash.Expr.ref(field) > ^num)
      "gte" -> filter(query, ^Ash.Expr.ref(field) >= ^num)
      "lt" -> filter(query, ^Ash.Expr.ref(field) < ^num)
      "lte" -> filter(query, ^Ash.Expr.ref(field) <= ^num)
      _ -> query
    end
  end

  @doc """
  A condition on a nullable boolean attribute. NULL counts as false, so
  "is false" and "is not true" both keep the rows that never had the flag
  set.
  """
  def apply_boolean_field(query, field, operator, value, negate) do
    bool_value = parse_boolean(value)
    effective_negate = if operator == "not_eq", do: true, else: negate

    case {bool_value, effective_negate} do
      {true, false} ->
        filter(query, ^Ash.Expr.ref(field) == true)

      {true, true} ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) == false)

      {false, false} ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) == false)

      {false, true} ->
        filter(query, ^Ash.Expr.ref(field) == true)
    end
  end

  @doc """
  The Ash expression that matches `term` against the path portion of a URL
  attribute — everything before the first `?`.

  `field_ref` is an `Ash.Expr.ref/1,2`: `ref(:url)` for an exchange,
  `ref([:session], :upstream_url)` across a relationship. `split_part(url,
  '?', 1)` is the SQL half of `QueryBuilder.url_path/1`; the delimiter
  rides as a bound parameter because a literal `?` in a fragment string is
  read as a placeholder. `QueryBuilder.apply_url_path_filter/3` ORs these
  together for the simple filter box.
  """
  def url_path_condition(field_ref, term) do
    pattern = "%#{QueryBuilder.escape_like_pattern(term)}%"
    expr(fragment("split_part(?, ?, 1) ILIKE ?", ^field_ref, ^"?", ^pattern))
  end

  @doc """
  A boolean from the shapes a query structure can carry. Anything not
  recognisably true is false.
  """
  def parse_boolean(true), do: true
  def parse_boolean(false), do: false
  def parse_boolean("true"), do: true
  def parse_boolean("false"), do: false
  def parse_boolean(1), do: true
  def parse_boolean(0), do: false
  def parse_boolean("1"), do: true
  def parse_boolean("0"), do: false
  def parse_boolean(_), do: false

  @doc """
  `{:ok, atom}` for a string naming an existing atom, `:error` otherwise.
  Never creates an atom from query input.
  """
  def safe_to_existing_atom(value) when is_binary(value) do
    {:ok, String.to_existing_atom(value)}
  rescue
    ArgumentError -> :error
  end

  @doc """
  The values of a list operator: a list as it is, a string split on commas
  with blanks dropped.
  """
  def parse_list_value(value) when is_list(value), do: value

  def parse_list_value(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  An integer from an integer or a string holding exactly one. Raises
  `ArgumentError` on anything else; `QueryBuilder.build_query/3` rescues
  that into a failed search.
  """
  def parse_integer(value) when is_integer(value), do: value

  def parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> raise ArgumentError, "expected integer, got: #{inspect(value)}"
    end
  end
end
