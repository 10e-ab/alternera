defmodule ReactiveProxy.Search.QueryBuilderTestResultTest do
  @moduledoc """
  Advanced search's "Test Result" filter must see SPY executions too.

  Mocks stamp `http_exchanges.test_execution_id` when the exchange is
  recorded, but a spy's execution is created after the exchange row and only
  points back through `test_executions.http_exchange_id` — the exchange's own
  `test_execution_id` stays nil. Filtering through `test_execution` (the
  belongs_to) therefore returned mocks only.
  """

  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution

  setup do
    tenant = create_tenant()
    spy = create_test!(tenant, :spy)
    mock = create_test!(tenant, :mock)

    # Spy: exchange first, execution points back via http_exchange_id only.
    spy_failed = create_exchange!(tenant, %{url: "https://example.com/spy-failed"})
    create_execution!(tenant, spy, spy_failed, :failure)

    spy_passed = create_exchange!(tenant, %{url: "https://example.com/spy-passed"})
    create_execution!(tenant, spy, spy_passed, :success)

    # Mock: execution first, exchange carries test_execution_id AND the
    # execution carries http_exchange_id (both are set on the mock path).
    mock_failed = create_exchange!(tenant, %{url: "https://example.com/mock-failed"})
    create_execution!(tenant, mock, mock_failed, :failure)

    # Plain exchange with no execution at all.
    create_exchange!(tenant, %{url: "https://example.com/plain"})

    {:ok,
     tenant: tenant, spy_failed: spy_failed, spy_passed: spy_passed, mock_failed: mock_failed}
  end

  test "eq failure returns spy AND mock failures", ctx do
    assert search(ctx.tenant, "eq", "failure") ==
             sorted([ctx.spy_failed.id, ctx.mock_failed.id])
  end

  test "eq success returns the passed spy", ctx do
    assert search(ctx.tenant, "eq", "success") == [ctx.spy_passed.id]
  end

  test "not_eq failure returns only exchanges with a non-failure execution", ctx do
    assert search(ctx.tenant, "not_eq", "failure") == [ctx.spy_passed.id]
  end

  test "in [success, failure] covers every executed exchange", ctx do
    assert search(ctx.tenant, "in", "success,failure") ==
             sorted([ctx.spy_failed.id, ctx.spy_passed.id, ctx.mock_failed.id])
  end

  defp search(tenant, operator, value) do
    structure = %{
      "combinator" => "and",
      "conditions" => [%{"field" => "test_result", "operator" => operator, "value" => value}]
    }

    {:ok, query} =
      HttpExchange
      |> TrafficQuery.all_history("test assertion: every seeded exchange")
      |> Ash.Query.for_read(:read, %{}, tenant: tenant.id, authorize?: false)
      |> QueryBuilder.build_query(structure)

    query
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(& &1.id)
    |> sorted()
  end

  defp sorted(ids), do: Enum.sort(ids)

  defp create_test!(tenant, type) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      name: "#{type} GET example",
      type: type,
      tenant_id: tenant.id,
      status_code: 200,
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_exchange!(tenant, attrs) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://example.com",
          status_code: 200,
          response_time_us: 100,
          client_ip: "127.0.0.1",
          request_headers: %{},
          response_headers: %{},
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now(),
          test_executed: true
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_execution!(tenant, test, exchange, result) do
    TestExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      test_id: test.id,
      http_exchange_id: exchange.id,
      match_type: :conditions,
      execution_type: test.type,
      execution_result: result
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
