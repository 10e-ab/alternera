defmodule Alternera.Search.QueryLimitsTest do
  @moduledoc "How much one search may ask for: the `|` terms of a filter, and a query's conditions."
  use ExUnit.Case, async: true

  alias Alternera.Search.Fields.HttpExchange, as: Fields
  alias Alternera.Search.QueryBuilder
  alias Alternera.Search.QueryValidator

  test "a repeated term is searched for once" do
    assert QueryBuilder.parse_or_terms("a| a |A|b|a") == ["a", "A", "b"]
  end

  test "a filter searches for at most 100 terms" do
    terms = 1..500 |> Enum.map_join("|", &"t#{&1}") |> QueryBuilder.parse_or_terms()
    assert length(terms) == 100
    assert hd(terms) == "t1"
  end

  test "a query has at most 100 conditions, its groups counted together" do
    assert {:ok, _query} = QueryValidator.validate(query(60, 40), Fields)
    assert {:error, [message]} = QueryValidator.validate(query(60, 41), Fields)
    assert message =~ "101 conditions"

    # The Search page's own check.
    assert {:ok, :valid} = QueryBuilder.validate_query(query(60, 40), Fields)
    assert {:error, [^message]} = QueryBuilder.validate_query(query(60, 41), Fields)
  end

  defp query(outer, inner) do
    %{
      "combinator" => "or",
      "conditions" => conditions(outer),
      "groups" => [%{"combinator" => "and", "conditions" => conditions(inner), "groups" => []}]
    }
  end

  defp conditions(n),
    do: List.duplicate(%{"field" => "url", "operator" => "contains", "value" => "a"}, n)
end
