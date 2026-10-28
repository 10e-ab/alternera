defmodule AlterneraProxy.Search.QueryBuilderTerminationTest do
  @moduledoc """
  `QueryBuilder.apply_termination_filter/2` (feature 038): the one predicate
  the monitor filter, the MCP search tool and the JSON:API share. A NULL
  termination is a pre-feature row and reads as completed.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()

    for termination <- [
          nil,
          nil,
          :client_aborted,
          :upstream_aborted,
          :proxy_refused,
          :proxy_error
        ] do
      attrs = %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/#{termination}",
        status_code: 200,
        requested_at: DateTime.utc_now(),
        response_time_us: 1_000,
        client_ip: "127.0.0.1"
      }

      attrs = if termination, do: Map.put(attrs, :termination, termination), else: attrs

      HttpExchange
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  defp terminations(value, tenant) do
    HttpExchange
    |> QueryBuilder.apply_termination_filter(value)
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(& &1.termination)
    |> Enum.sort()
  end

  test "no value ⇒ no filter", %{tenant: tenant} do
    all =
      [nil, :client_aborted, nil, :proxy_refused, :proxy_error, :upstream_aborted]
      |> Enum.sort()

    assert terminations(nil, tenant) == all
    assert terminations("", tenant) == all
  end

  test "delivered includes the pre-feature NULL rows", %{tenant: tenant} do
    assert terminations("completed", tenant) == Enum.sort([nil, nil])
  end

  test "terminated is every abort kind", %{tenant: tenant} do
    assert terminations("terminated", tenant) ==
             Enum.sort([:client_aborted, :upstream_aborted, :proxy_refused, :proxy_error])
  end

  test "an exact kind", %{tenant: tenant} do
    assert terminations("client_aborted", tenant) == [:client_aborted]
    assert terminations("upstream_aborted", tenant) == [:upstream_aborted]
    assert terminations("proxy_refused", tenant) == [:proxy_refused]
    assert terminations("proxy_error", tenant) == [:proxy_error]
  end

  test "an unknown value is ignored, not an error", %{tenant: tenant} do
    assert length(terminations("bogus", tenant)) == 6
  end
end
