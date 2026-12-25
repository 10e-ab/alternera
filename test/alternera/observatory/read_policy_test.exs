defmodule Alternera.Observatory.ReadPolicyTest do
  @moduledoc """
  A run holds the runner's raw output and the target's hosts and ports,
  installation-wide, so only a super admin reads runs, their results and
  their metrics directly (the JSON:API); the Observatory's pages read as
  the system.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Observatory.{PerformanceMetric, TestResult, TestRun}

  @system Alternera.SystemActor.new()

  setup do
    {:ok, run} = TestRun.create(%{type: :system, trigger: :manual}, actor: @system)
    tenant = create_tenant()
    %{run: run, tenant: tenant}
  end

  test "a tenant admin of any tenant reads none of them", %{run: run, tenant: tenant} do
    admin = create_user(%{current_tenant_id: tenant.id, role: :tenant_admin})

    for resource <- [TestRun, TestResult, PerformanceMetric] do
      assert {:ok, []} = Ash.read(resource, actor: admin), inspect(resource)
    end

    assert {:error, _} = Ash.get(TestRun, run.id, actor: admin)
  end

  test "a super admin and the system read runs", %{run: run} do
    super_admin = create_user(%{is_super_admin: true})

    assert {:ok, %{id: id}} = Ash.get(TestRun, run.id, actor: super_admin)
    assert id == run.id
    assert {:ok, %{id: ^id}} = Ash.get(TestRun, run.id, actor: @system)
  end
end
