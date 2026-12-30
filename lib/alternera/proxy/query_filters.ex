defmodule Alternera.Proxy.QueryFilters do
  @moduledoc """
  The query filters `Proxy`'s own reads use, under `Search`, which sits above
  it: `Search.QueryBuilder` and `Search.FieldOps` delegate here, so a filter box
  and a list action read a value the same way.
  """

  import Ash.Query
  import Ash.Expr

  require Logger

  alias Alternera.MaskedSearch
  alias Alternera.Proxy.TraceContext

  # Each term of a text filter is a scan of its own, masked and unmasked
  # (`MaskedSearch`), so their number is bounded.
  @max_or_terms 100

  @doc """
  Parse OR-separated search terms: a repeated one once, and at most
  #{@max_or_terms} of them (more is logged).

  ## Examples

      parse_or_terms("foo|bar|baz")  # ["foo", "bar", "baz"]
      parse_or_terms("single")       # ["single"]
  """
  def parse_or_terms(nil), do: []
  def parse_or_terms(""), do: []

  def parse_or_terms(search_string) do
    search_string
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> cap_terms()
  end

  defp cap_terms(terms) do
    case Enum.split(terms, @max_or_terms) do
      {terms, []} ->
        terms

      {terms, more} ->
        Logger.warning(
          "A filter names #{length(terms) + length(more)} alternatives: only the first " <>
            "#{@max_or_terms} are searched for"
        )

        terms
    end
  end

  @doc """
  Escape special SQL LIKE pattern characters to prevent SQL injection.

  Escapes `%`, `_`, and `\\` which have special meaning in SQL LIKE patterns.
  """
  def escape_like_pattern(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  def escape_like_pattern(value), do: value

  @doc """
  The Ash expression that matches `term` against the path portion of a URL
  attribute — everything before the first `?`.

  `field_ref` is an `Ash.Expr.ref/1,2`: `ref(:url)` for an exchange,
  `ref([:session], :upstream_url)` across a relationship. `split_part(url,
  '?', 1)` is the SQL half of `QueryBuilder.url_path/1`; the delimiter
  rides as a bound parameter because a literal `?` in a fragment string is
  read as a placeholder. `apply_url_path_filter/3` ORs these together for
  the simple filter box.
  """
  def url_path_condition(field_ref, term) do
    pattern = "%#{escape_like_pattern(term)}%"
    expr(fragment("split_part(?, ?, 1) ILIKE ?", ^field_ref, ^"?", ^pattern))
  end

  @doc """
  Match pre-parsed OR terms against the path portion of a URL field.

  The query string is deliberately out of scope. Every surface renders URLs
  with it stripped (`display_url/1`, `strip_query_params/1`) because the raw
  query string is not masked, so a filter that read the hidden half reported
  hits the operator could not see in the row. Query-string values have their
  own filter, which reads the parsed `query_params` map.

  `field_ref` is an `Ash.Expr.ref/1,2` — `ref(:url)` for an exchange,
  `ref([:session], :upstream_url)` across a relationship.

  ## Examples

      apply_url_path_filter(query, ["complete/search"], ref(:url))
  """
  def apply_url_path_filter(query, [], _field_ref), do: query

  def apply_url_path_filter(query, [first | rest], field_ref) do
    condition =
      Enum.reduce(rest, url_path_condition(field_ref, first), fn term, acc ->
        expr(^acc or ^url_path_condition(field_ref, term))
      end)

    filter(query, ^condition)
  end

  @doc """
  Filter a uuid attribute to one full UUID.

  The value must pass `Ecto.UUID.cast/1` as given, the rule
  `QueryBuilder.validate_uuid_filter/1` shows its message for; anything else — a
  fragment, a `|` list, surrounding whitespace — matches no rows rather
  than being searched or dropped, so the results never contradict the
  field's error. Blank is a no-op.

  ## Examples

      apply_uuid_filter(query, :session_id, "550e8400-e29b-41d4-a716-446655440000")
  """
  def apply_uuid_filter(query, _field, nil), do: query
  def apply_uuid_filter(query, _field, ""), do: query

  def apply_uuid_filter(query, field, value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> filter(query, ^ref(field) == ^uuid)
      :error -> filter(query, false)
    end
  end

  @doc """
  Filter exchanges to the calls one exchange's pipeline made through Request
  steps (`parent_exchange_id`). One full UUID, as `apply_uuid_filter/3`
  reads it; a value that is not one matches no rows. Blank is a no-op.
  """
  def apply_parent_exchange_filter(query, value),
    do: apply_uuid_filter(query, :parent_exchange_id, value)

  @doc """
  Filter exchanges to one trace (`Proxy.TraceContext`): the rows whose
  `trace_id` is it, and the row whose own id is (it stores none). The value
  is 32 hex digits, a dashed UUID or a whole `traceparent`
  (`TraceContext.from_input/1`); anything else matches no rows. Blank is a
  no-op. The caller's own time range bounds the read: this filter names
  `id`, which `RequireTimeRange` would otherwise take for a bound.
  """
  def apply_trace_filter(query, nil), do: query
  def apply_trace_filter(query, ""), do: query

  def apply_trace_filter(query, value) do
    case TraceContext.from_input(value) do
      {:ok, trace_id} -> filter(query, trace_id == ^trace_id or id == ^trace_id)
      :error -> filter(query, false)
    end
  end

  @doc """
  Filter exchanges to one value of the tenant's correlation header
  (`Proxy.CorrelationHeader`), whole and as sent. Blank is a no-op. `masked`
  is the search's masking configuration (`MaskedSearch.config/1`): where the
  header is masked, nothing matches, nor does a row whose value came from
  another masked header.
  """
  def apply_correlation_filter(query, value, _masked) when value in [nil, ""], do: query

  def apply_correlation_filter(query, value, masked) do
    if MaskedSearch.correlation_masked?(masked),
      do: match_nothing(query),
      else: query |> filter(correlation_id == ^value) |> visible_correlation(masked)
  end

  @doc """
  Leaves out the rows whose correlation id is the value of a request header
  masked for the search (`MaskedSearch.ash_correlation_visible/3`).
  """
  def visible_correlation(query, masked) do
    visible =
      MaskedSearch.ash_correlation_visible(masked, ref(:correlation_id), ref(:request_headers))

    if visible == true, do: query, else: filter(query, ^visible)
  end

  @doc """
  A filter no row passes, which keeps the query's other filters.
  `filter(query, false)` drops them, the time range with them, and
  `Preparations.RequireTimeRange` then refuses the read instead of answering
  nothing.
  """
  def match_nothing(query), do: filter(query, is_nil(id))
end
