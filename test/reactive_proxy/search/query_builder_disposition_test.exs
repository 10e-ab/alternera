defmodule ReactiveProxy.Search.QueryBuilderDispositionTest do
  @moduledoc """
  `QueryBuilder.apply_disposition_filter/2` (feature 038): the one predicate
  the monitor filter, the MCP search tool and the JSON:API share. A NULL
  disposition is a pre-feature row and reads as delivered.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()

    for disposition <- [nil, :delivered, :client_aborted, :upstream_aborted, :proxy_error] do
      attrs = %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/#{disposition}",
        status_code: 200,
        requested_at: DateTime.utc_now(),
        response_time_us: 1_000,
        client_ip: "127.0.0.1"
      }

      attrs = if disposition, do: Map.put(attrs, :disposition, disposition), else: attrs

      HttpExchange
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  defp dispositions(value, tenant) do
    HttpExchange
    |> QueryBuilder.apply_disposition_filter(value)
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(& &1.disposition)
    |> Enum.sort()
  end

  test "no value ⇒ no filter", %{tenant: tenant} do
    all = [nil, :client_aborted, :delivered, :proxy_error, :upstream_aborted] |> Enum.sort()
    assert dispositions(nil, tenant) == all
    assert dispositions("", tenant) == all
  end

  test "delivered includes the pre-feature NULL rows", %{tenant: tenant} do
    assert dispositions("delivered", tenant) == Enum.sort([nil, :delivered])
  end

  test "not_delivered is every abort kind", %{tenant: tenant} do
    assert dispositions("not_delivered", tenant) ==
             Enum.sort([:client_aborted, :upstream_aborted, :proxy_error])
  end

  test "an exact kind", %{tenant: tenant} do
    assert dispositions("client_aborted", tenant) == [:client_aborted]
    assert dispositions("upstream_aborted", tenant) == [:upstream_aborted]
    assert dispositions("proxy_error", tenant) == [:proxy_error]
  end

  test "an unknown value is ignored, not an error", %{tenant: tenant} do
    assert length(dispositions("bogus", tenant)) == 5
  end
end
