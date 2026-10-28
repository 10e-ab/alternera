defmodule AlterneraProxy.Testing.ProbeExecutorEnvironmentTest do
  @moduledoc """
  A probe run from the Tests page or by its schedule passed no environment to
  the executor, so the test's own **Environment** field was ignored and a
  variable that exists only in that environment failed the run as missing.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  alias AlterneraProxy.Testing.{Environment, ProbeExecutor, Test, TestExecution, Variable}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    env =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Staging"}, tenant: tenant.id)
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: "PROBE_HOST", value: "127.0.0.1:9", is_global: false, environment_id: env.id},
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)

    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Env probe #{System.unique_integer([:positive])}",
          type: :probe,
          enabled: true,
          status_code: 200,
          environment_id: env.id,
          target_url: "http://{{PROBE_HOST}}/health",
          timeout_ms: 1_000,
          conditions: %{}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, probe: test}
  end

  defp failure_reasons(test) do
    # Executions live in a partitioned traffic table that refuses an unbounded read.
    since = DateTime.add(DateTime.utc_now(), -60, :second)

    TestExecution
    |> Ash.Query.filter(test_id == ^test.id and inserted_at >= ^since)
    |> Ash.read!(authorize?: false, tenant: test.tenant_id)
    |> Enum.map(& &1.failure_reason)
  end

  test "a run without an explicit environment uses the test's own", %{tenant: tenant, probe: test} do
    ProbeExecutor.execute(test, tenant.id, triggered_by: :manual)

    reasons = failure_reasons(test)
    assert reasons != []
    refute Enum.any?(reasons, &(is_binary(&1) and String.starts_with?(&1, "Missing variable")))
  end

  test "an explicit nil environment still means global only", %{tenant: tenant, probe: test} do
    assert {:ok, %{failure_reason: "Missing variable: {{PROBE_HOST}}"}} =
             ProbeExecutor.execute(test, tenant.id, triggered_by: :manual, environment_id: nil)
  end
end
