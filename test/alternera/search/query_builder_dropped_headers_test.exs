defmodule Alternera.Search.QueryBuilderDroppedHeadersTest do
  @moduledoc """
  The forwarding headers a reverse site dropped from a client's request
  (`http_exchanges.dropped_request_headers`) are searchable: the quick
  Headers and All filters and the read action's `headers_contain` match
  them with the recorded headers, the timeline's Ecto copy does too, and
  the advanced search has a field for them alone, **Dropped Headers**. The
  advanced **Headers** field stays the headers as recorded.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Ecto.Query

  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Search.QueryBuilder
  alias AlterneraWeb.Search.Targets.HttpExchanges

  setup do
    tenant = create_tenant()

    rows = [
      {"plain", %{}},
      {"dropped",
       %{
         direction: :reverse,
         dropped_request_headers: %{
           "x-original-url" => "/admin",
           "x-forwarded-prefix" => "/internal"
         }
       }}
    ]

    for {slug, extra} <- rows do
      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            method: "GET",
            url: "https://example.com/#{slug}",
            status_code: 200,
            request_headers: %{"host" => "example.com"},
            requested_at: DateTime.utc_now(),
            response_time_us: 1_000,
            client_ip: "127.0.0.1"
          },
          extra
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  defp matching(tenant, field, operator, value) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{"field" => field, "operator" => operator, "value" => value, "enabled" => true}
      ]
    }

    {:ok, built} =
      QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), query)

    read(built, tenant)
  end

  defp read(query, tenant) do
    query
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end

  defp quick(tenant, apply),
    do: HttpExchange |> QueryBuilder.search_stored_values() |> apply.() |> read(tenant)

  test "the field is offered by the picker and passes validation" do
    assert %{label: "Dropped Headers"} = QueryBuilder.supported_fields()["dropped_headers"]

    assert {:ok, :valid} =
             QueryBuilder.validate_query(%{
               "combinator" => "and",
               "conditions" => [
                 %{"field" => "dropped_headers", "operator" => "contains", "value" => "x"}
               ]
             })
  end

  describe "the Dropped Headers field" do
    test "contains scans the dropped headers, names and values", %{tenant: tenant} do
      assert matching(tenant, "dropped_headers", "contains", "x-original-url") == ["dropped"]
      assert matching(tenant, "dropped_headers", "contains", "/internal") == ["dropped"]
      assert matching(tenant, "dropped_headers", "contains", "example.com") == []
      assert matching(tenant, "dropped_headers", "not_contains", "x-original-url") == ["plain"]
    end

    test "eq takes a key and value, the key alone for presence", %{tenant: tenant} do
      pair = %{"key" => "X-Original-URL", "value" => "/admin"}
      assert matching(tenant, "dropped_headers", "eq", pair) == ["dropped"]

      assert matching(tenant, "dropped_headers", "eq", %{pair | "value" => "/other"}) == []

      present = %{"key" => "x-forwarded-prefix", "value" => ""}
      assert matching(tenant, "dropped_headers", "eq", present) == ["dropped"]
      assert matching(tenant, "dropped_headers", "not_eq", present) == ["plain"]
    end

    test "the Headers field stays the headers as recorded", %{tenant: tenant} do
      assert matching(tenant, "headers", "contains", "x-original-url") == []

      assert matching(tenant, "headers", "eq", %{"key" => "x-original-url", "value" => ""}) == []
    end
  end

  describe "the quick filters" do
    test "Headers matches a dropped header's name and value", %{tenant: tenant} do
      assert quick(tenant, &QueryBuilder.apply_headers_filter(&1, "x-original-url")) == [
               "dropped"
             ]

      assert quick(tenant, &QueryBuilder.apply_headers_filter(&1, "nothing|/internal")) == [
               "dropped"
             ]

      assert quick(tenant, &QueryBuilder.apply_headers_filter(&1, "example.com")) == [
               "dropped",
               "plain"
             ]
    end

    test "All matches one too", %{tenant: tenant} do
      assert quick(tenant, &QueryBuilder.apply_all_filter(&1, "x-forwarded-prefix")) == [
               "dropped"
             ]
    end

    test "the read action's headers_contain matches one", %{tenant: tenant} do
      urls =
        HttpExchange
        |> Ash.Query.for_read(:search, %{tenant_id: tenant.id, headers_contain: "X-Original-URL"})
        |> Ash.read!(tenant: tenant.id, authorize?: false)
        |> Enum.map(& &1.url)

      assert urls == ["https://example.com/dropped"]
    end

    test "the timeline's Ecto copy matches one", %{tenant: tenant} do
      {:ok, tenant_bin} = Ecto.UUID.dump(tenant.id)
      base = from(e in "http_exchanges", where: e.tenant_id == ^tenant_bin, select: e.url)

      {:ok, query} =
        HttpExchanges.simple_timeline_ecto(base, %{"headers" => "x-original-url"}, nil)

      assert Repo.all(query) == ["https://example.com/dropped"]
    end
  end
end
