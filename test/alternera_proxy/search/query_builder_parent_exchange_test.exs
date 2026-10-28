defmodule AlterneraProxy.Search.QueryBuilderParentExchangeTest do
  @moduledoc """
  The `parent_exchange_id` search field: the exchange whose pipeline's
  Request step made a call. Equality on one full UUID only, so the picker
  offers `eq` and `not_eq` and nothing that matches a fragment.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()
    parent = seed(tenant, "parent", %{})
    other = seed(tenant, "other", %{})
    seed(tenant, "call-1", %{parent_exchange_id: parent.id})
    seed(tenant, "call-2", %{parent_exchange_id: parent.id})
    seed(tenant, "other-call", %{parent_exchange_id: other.id})

    %{tenant: tenant, parent: parent}
  end

  @all ~w(call-1 call-2 other other-call parent)

  defp seed(tenant, slug, extra) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://example.com/#{slug}",
          status_code: 200,
          requested_at: DateTime.utc_now(),
          response_time_us: 1_000,
          client_ip: "127.0.0.1"
        },
        extra
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp matching(tenant, operator, value, not_flag \\ false) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{
          "field" => "parent_exchange_id",
          "operator" => operator,
          "value" => value,
          "enabled" => true,
          "not" => not_flag
        }
      ]
    }

    {:ok, built} =
      QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), query)

    built
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end

  test "the picker offers it with equality only, and a query naming it validates" do
    assert %{operators: [:eq, :not_eq]} = QueryBuilder.supported_fields()["parent_exchange_id"]

    assert {:ok, :valid} =
             QueryBuilder.validate_query(%{
               "combinator" => "and",
               "conditions" => [
                 %{
                   "field" => "parent_exchange_id",
                   "operator" => "eq",
                   "value" => Ecto.UUID.generate()
                 }
               ]
             })
  end

  test "eq finds the calls of one exchange", %{tenant: tenant, parent: parent} do
    assert matching(tenant, "eq", parent.id) == ["call-1", "call-2"]
  end

  test "not_eq and a negated eq keep every other row, those without a parent too",
       %{tenant: tenant, parent: parent} do
    assert matching(tenant, "not_eq", parent.id) == @all -- ["call-1", "call-2"]
    assert matching(tenant, "eq", parent.id, true) == @all -- ["call-1", "call-2"]
  end

  test "a value that is not a UUID matches nothing, and everything negated", %{tenant: tenant} do
    assert matching(tenant, "eq", "0199b000") == []
    assert matching(tenant, "not_eq", "0199b000") == @all
  end
end
