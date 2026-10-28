defmodule AlterneraProxy.Search.QueryBuilderForwardedTargetTest do
  @moduledoc """
  Where a pipeline sent a request (`forwarded_url`, `forwarded_host`) is
  searchable: two advanced-search fields, the `all` text match, and the
  MCP `search_http_proxy_logs` result, which carries both when set.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.ProxyTools
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()

    rows = [
      {"plain", %{}},
      {"moved",
       %{
         forwarded_url: "http://10.0.0.5:8080/internal/orders?token=abc",
         forwarded_host: "internal.example"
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

    built
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> slugs()
  end

  defp slugs(exchanges),
    do: exchanges |> Enum.map(&(&1.url |> String.split("/") |> List.last())) |> Enum.sort()

  test "both fields are offered by the picker and pass validation" do
    fields = QueryBuilder.supported_fields()

    for field <- ~w(forwarded_url forwarded_host) do
      assert Map.has_key?(fields, field)

      assert {:ok, :valid} =
               QueryBuilder.validate_query(%{
                 "combinator" => "and",
                 "conditions" => [%{"field" => field, "operator" => "contains", "value" => "x"}]
               })
    end
  end

  test "forwarded_url contains matches the path, not the query", %{tenant: tenant} do
    assert matching(tenant, "forwarded_url", "contains", "internal/orders") == ["moved"]
    assert matching(tenant, "forwarded_url", "contains", "token") == []
  end

  test "a negated match keeps the exchanges no pipeline moved", %{tenant: tenant} do
    assert matching(tenant, "forwarded_url", "not_contains", "internal") == ["plain"]
    assert matching(tenant, "forwarded_host", "not_eq", "internal.example") == ["plain"]
  end

  test "forwarded_host equals", %{tenant: tenant} do
    assert matching(tenant, "forwarded_host", "eq", "internal.example") == ["moved"]
  end

  test "the all text match covers the forwarded URL", %{tenant: tenant} do
    query =
      HttpExchange
      |> QueryBuilder.search_stored_values()
      |> QueryBuilder.apply_all_filter("10.0.0.5")

    assert query
           |> TrafficQuery.all_history("test assertion: every seeded row")
           |> Ash.read!(authorize?: false, tenant: tenant.id)
           |> slugs() == ["moved"]
  end

  test "the MCP search result carries the forwarded target, its query masked like url's",
       %{tenant: tenant} do
    actor = member_with_key(tenant, :tenant_admin)

    {:ok, %{logs: logs}} =
      ProxyTools
      |> Ash.ActionInput.for_action(:search_http_proxy_logs, %{hours: 1},
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()

    moved = Enum.find(logs, &String.ends_with?(&1.url, "/moved"))
    plain = Enum.find(logs, &String.ends_with?(&1.url, "/plain"))

    assert moved.forwarded_url =~ "http://10.0.0.5:8080/internal/orders"
    assert moved.forwarded_host == "internal.example"
    refute Map.has_key?(plain, :forwarded_url)
    refute Map.has_key?(plain, :forwarded_host)
  end
end
