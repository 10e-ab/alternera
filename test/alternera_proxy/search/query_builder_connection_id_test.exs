defmodule AlterneraProxy.Search.QueryBuilderConnectionIdTest do
  @moduledoc """
  Advanced search can filter on a connection id.

  The simple form has had a **Connection ID** box since it was built, but the
  condition tree offered no field for it, so the one filter that ties an
  exchange back to the connection it rode on could not take part in an
  AND/OR query. The field matches EITHER end of the hop — an id copied out of
  the Connections tab belongs to whichever subtab the reader was on.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  @inbound "0199a1a0-0000-7000-8000-00000000in01" |> String.replace("in", "aa")
  @outbound "0199a1a0-0000-7000-8000-00000000out1" |> String.replace("out", "bbb")
  @other "0199a1a0-0000-7000-8000-00000000cccc"

  setup do
    tenant = create_tenant()

    create_exchange(tenant, "https://api.example.test/inbound-side",
      inbound_connection_id: @inbound
    )

    create_exchange(tenant, "https://api.example.test/outbound-side",
      outbound_connection_id: @outbound
    )

    create_exchange(tenant, "https://api.example.test/unrelated",
      inbound_connection_id: @other,
      outbound_connection_id: @other
    )

    %{tenant: tenant}
  end

  defp create_exchange(tenant, url, attrs) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Enum.into(attrs, %{
        tenant_id: tenant.id,
        method: "GET",
        url: url,
        status_code: 200,
        requested_at: DateTime.utc_now(),
        response_time_us: 1_000,
        client_ip: "127.0.0.1"
      })
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp matched(condition, tenant) do
    structure = %{
      "combinator" => "and",
      "conditions" => [Map.merge(%{"field" => "connection_id"}, condition)],
      "groups" => []
    }

    {:ok, query} = QueryBuilder.build_query(HttpExchange, structure)

    query
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&Path.basename(&1.url))
    |> Enum.sort()
  end

  test "the picker offers the field" do
    assert %{label: "Connection ID"} = QueryBuilder.supported_fields()["connection_id"]
  end

  test "equals matches the inbound end", %{tenant: tenant} do
    assert matched(%{"operator" => "eq", "value" => @inbound}, tenant) == ["inbound-side"]
  end

  test "equals matches the outbound end", %{tenant: tenant} do
    assert matched(%{"operator" => "eq", "value" => @outbound}, tenant) == ["outbound-side"]
  end

  test "contains matches a partial id", %{tenant: tenant} do
    assert matched(%{"operator" => "contains", "value" => "0000bbb1"}, tenant) ==
             ["outbound-side"]
  end

  test "not equals excludes the exchange on that connection", %{tenant: tenant} do
    assert matched(%{"operator" => "not_eq", "value" => @inbound}, tenant) ==
             ["outbound-side", "unrelated"]
  end

  test "the row's NOT toggle cancels a not_eq operator", %{tenant: tenant} do
    assert matched(%{"operator" => "not_eq", "value" => @inbound, "not" => true}, tenant) ==
             ["inbound-side"]
  end

  # An exchange can have one end and not the other, and NULL breaks a naive
  # NOT: it must not swallow the rows that have no connection id at all.
  test "does not contain keeps the exchanges with no id on that side", %{tenant: tenant} do
    assert matched(%{"operator" => "not_contains", "value" => "0000bbb1"}, tenant) ==
             ["inbound-side", "unrelated"]
  end

  test "a value that is no id at all matches nothing rather than everything", %{tenant: tenant} do
    assert matched(%{"operator" => "eq", "value" => "not-an-id"}, tenant) == []
  end
end
