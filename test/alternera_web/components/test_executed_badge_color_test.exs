defmodule AlterneraWeb.Components.TestExecutedBadgeColorTest do
  @moduledoc """
  A mock whose request assertions failed still SERVED the client its canned
  response. The row must say so — and must not look like a spy whose
  assertions failed, where the client got the real upstream response and the
  result was wrong.

  Hence orange with the beaker (mock answered, request drifted) versus red with
  the x-circle (assertions failed on live traffic).
  """

  use Alternera.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import Alternera.TestHelpers

  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.Components.HttpExchangeComponents

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp create_test!(tenant, type) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      name: "#{type} PUT /engineering-parts/300011133",
      type: type,
      tenant_id: tenant.id,
      status_code: 200,
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "PUT"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_execution!(tenant, test, result) do
    TestExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      test_id: test.id,
      match_type: :conditions,
      execution_type: test.type,
      execution_result: result
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp badge(tenant, test, execution) do
    render_component(&HttpExchangeComponents.test_executed_badge/1,
      test_executed: true,
      test_id: test.id,
      test_execution_id: execution && execution.id,
      tenant_id: tenant.id,
      test_assertion_failed: is_nil(execution)
    )
  end

  test "a mock with failed request assertions is orange, not red", %{tenant: tenant} do
    mock = create_test!(tenant, :mock)
    execution = create_execution!(tenant, mock, :failure)

    html = badge(tenant, mock, execution)

    assert html =~ "alternera-pill-orange"
    refute html =~ "bg-red-700"
    assert html =~ "hero-beaker", "the mock DID answer — an x-circle would misreport it"
    assert html =~ "served, but its request assertions failed"
  end

  test "a spy with failed assertions stays red", %{tenant: tenant} do
    spy = create_test!(tenant, :spy)
    execution = create_execution!(tenant, spy, :failure)

    html = badge(tenant, spy, execution)

    assert html =~ "bg-red-700"
    refute html =~ "alternera-pill-orange"
    assert html =~ "hero-x-circle"
  end

  test "a mock whose assertions passed keeps the success colour", %{tenant: tenant} do
    mock = create_test!(tenant, :mock)
    execution = create_execution!(tenant, mock, :success)

    html = badge(tenant, mock, execution)

    assert html =~ "alternera-pill-green"
    refute html =~ "alternera-pill-orange"
  end

  test "an assertion-free mock hit with no execution loaded is green, as when loaded", %{
    tenant: tenant
  } do
    mock = create_test!(tenant, :mock)

    html =
      render_component(&HttpExchangeComponents.test_executed_badge/1,
        test_executed: true,
        test_id: mock.id,
        tenant_id: tenant.id,
        test_assertion_failed: false
      )

    assert html =~ "alternera-pill-green"
    assert html =~ "hero-check-circle"
    refute html =~ "alternera-pill-orange"
  end

  test "the row's recorded kind names the badge over the loaded test's", %{tenant: tenant} do
    # A mock-typed test whose exchange was recorded as a spy reads as a spy:
    # the kind no longer depends on the test as it is now.
    test = create_test!(tenant, :mock)

    html =
      render_component(&HttpExchangeComponents.test_executed_badge/1,
        test_executed: true,
        test_id: test.id,
        tenant_id: tenant.id,
        test_assertion_failed: true,
        test_kind: :spy
      )

    assert html =~ "bg-red-700"
    refute html =~ "alternera-pill-orange"
    assert html =~ "Spy"
  end

  test "a mock flagged on the exchange is orange even without an execution row", %{tenant: tenant} do
    # The exchange carries `test_assertion_failed` directly; the badge must not
    # need the execution row to colour it.
    mock = create_test!(tenant, :mock)

    html = badge(tenant, mock, nil)

    assert html =~ "alternera-pill-orange"
    assert html =~ "hero-beaker"
  end

  # The badge is drawn for every row of the monitor's table: a row that ran
  # no test draws nothing and must read nothing (it read its execution once).
  test "a row that ran no test reads no test or execution", %{tenant: tenant} do
    me = self()
    id = "badge-reads-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:alternera, :repo, :query],
      fn _event, _measurements, %{source: source}, _ ->
        if self() == me, do: send(me, {id, source})
      end,
      nil
    )

    html =
      try do
        render_component(&HttpExchangeComponents.test_executed_badge/1,
          test_executed: false,
          exchange_id: Ecto.UUID.generate(),
          tenant_id: tenant.id
        )
      after
        :telemetry.detach(id)
      end

    refute html =~ "test-badge"
    refute_received {^id, _source}
  end
end
