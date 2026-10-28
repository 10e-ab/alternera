defmodule AlterneraProxy.Search.RetiredFieldAliasTest do
  @moduledoc """
  "exchange_id" was a second name for "id" that the advanced builder offered,
  so saved searches and bookmarked queries carry it. Dropping it from the
  picker is right; dropping it from what a query may CONTAIN made every such
  saved search fail validation instead of running.

  The response-time field is entered in milliseconds and stored in
  microseconds, and its "(ms)" label invites a fraction.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Search.QueryBuilder

  defp query(condition),
    do: %{"combinator" => "and", "conditions" => [condition]}

  test "a saved search naming the retired exchange_id still runs" do
    structure =
      query(%{
        "field" => "exchange_id",
        "operator" => "eq",
        "value" => "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
      })

    assert {:ok, :valid} = QueryBuilder.validate_query(structure)
    assert {:ok, %Ash.Query{}} = QueryBuilder.build_query(HttpExchange, structure)
  end

  test "the picker no longer offers it" do
    refute Map.has_key?(QueryBuilder.supported_fields(), "exchange_id")
    assert Map.has_key?(QueryBuilder.supported_fields(), "id")
  end

  test "a fractional millisecond is a query, not a failure" do
    structure = query(%{"field" => "response_time_us", "operator" => "gt", "value" => "1.5"})

    assert {:ok, %Ash.Query{}} = QueryBuilder.build_query(HttpExchange, structure)
  end

  test "a whole millisecond still builds" do
    structure = query(%{"field" => "response_time_us", "operator" => "gt", "value" => "500"})

    assert {:ok, %Ash.Query{}} = QueryBuilder.build_query(HttpExchange, structure)
  end
end
