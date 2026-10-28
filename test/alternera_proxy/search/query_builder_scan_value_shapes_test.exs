defmodule AlterneraProxy.Search.QueryBuilderScanValueShapesTest do
  @moduledoc """
  What a `contains` scan over headers or query params does with a value that
  is not a plain string.

  `validate_condition/1` checks that a condition names a field and an
  operator, never that the value suits them, and an advanced query is plain
  URL or saved-search JSON — so these handlers receive lists, maps and
  integers in practice. A multi-select saved under `in` and later switched to
  `contains` is the ordinary way to produce a list.

  A list used to reach `String.downcase/1` and raise, which `build_query/2`'s
  blanket rescue turned into a failed SEARCH rather than one ignored
  condition. These tests pin the rule the rest of the file follows: a value
  that carries nothing to search for is a no-op, and the rest of the query
  still runs.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()

    rows = [
      {"alpha", %{"x-marker" => "alpha"}, "?team=alpha"},
      {"beta", %{"x-marker" => "beta"}, "?team=beta"}
    ]

    for {slug, headers, qs} <- rows do
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/#{slug}#{qs}",
        status_code: 200,
        requested_at: DateTime.utc_now(),
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        request_headers: headers,
        response_headers: %{"content-type" => "text/plain"},
        query_params: %{"team" => slug}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  defp slugs(tenant, conditions) do
    {:ok, built} =
      QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), %{
        "combinator" => "and",
        "conditions" => conditions
      })

    built
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last() |> String.split("?") |> hd()))
    |> Enum.sort()
  end

  defp condition(field, operator, value) do
    %{"field" => field, "operator" => operator, "value" => value, "enabled" => true}
  end

  for field <- ["headers", "query_params"] do
    describe "#{field} contains with an awkward value" do
      @field field

      test "a plain string still scans", %{tenant: tenant} do
        assert slugs(tenant, [condition(@field, "contains", "alpha")]) == ["alpha"]
      end

      test "a list takes its first element instead of raising", %{tenant: tenant} do
        assert slugs(tenant, [condition(@field, "contains", ["alpha", "beta"])]) == ["alpha"]
      end

      test "a {key, value} map scans on its value", %{tenant: tenant} do
        assert slugs(tenant, [condition(@field, "contains", %{"key" => "k", "value" => "beta"})]) ==
                 ["beta"]
      end

      test "an integer is stringified rather than raising", %{tenant: tenant} do
        # Matches nothing here, but it must be a query, not an exception.
        assert slugs(tenant, [condition(@field, "contains", 200)]) == []
      end

      test "a value carrying nothing to search for is a no-op", %{tenant: tenant} do
        for empty <- [
              "",
              [],
              nil,
              %{"key" => "k"},
              %{"key" => "k", "value" => ""},
              %{"key" => "k", "value" => nil}
            ] do
          assert slugs(tenant, [condition(@field, "contains", empty)]) == ["alpha", "beta"],
                 "contains #{inspect(empty)} should not have filtered anything"
        end
      end

      test "not_contains with nothing to search for keeps every row, not none", %{tenant: tenant} do
        # The old `%%` pattern made this exclude everything on the strength of
        # a value nobody supplied.
        assert slugs(tenant, [condition(@field, "not_contains", %{"key" => "k"})]) ==
                 ["alpha", "beta"]

        assert slugs(tenant, [condition(@field, "not_contains", [])]) == ["alpha", "beta"]
      end

      test "not_contains with a list negates its first element", %{tenant: tenant} do
        assert slugs(tenant, [condition(@field, "not_contains", ["alpha"])]) == ["beta"]
      end

      test "an unusable value does not take the rest of the query down with it", %{
        tenant: tenant
      } do
        # The whole point: one bad condition is ignored, the siblings still
        # filter, and the search returns rows instead of an error.
        assert slugs(tenant, [
                 condition(@field, "contains", ["alpha", "beta"]),
                 condition("method", "eq", "GET")
               ]) == ["alpha"]
      end
    end
  end

  describe "build_query/2 no longer fails outright" do
    test "a list on a contains condition builds a query instead of erroring" do
      for field <- ["headers", "query_params"] do
        assert {:ok, %Ash.Query{}} =
                 QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), %{
                   "combinator" => "and",
                   "conditions" => [condition(field, "contains", ["a", "b"])]
                 })
      end
    end
  end
end
