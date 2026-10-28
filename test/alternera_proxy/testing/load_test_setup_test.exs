defmodule AlterneraProxy.Testing.LoadTestSetupTest do
  @moduledoc """
  `Testing.LoadTestSetup.reset_tenant_settings/1` of the Load Test tenant
  also takes away a load run's pipeline profile (spec 047, T071): its
  pipelines go and the tenant is back in interpreted mode. Another tenant's
  reset leaves profiles, compiled mode and the held-bytes budget alone.
  """
  # async: false — the profile is installed compiled, which compiles off the
  # test process (the sandbox must be shared) and loads a module into the one
  # global code server.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Storage
  alias AlterneraProxy.ScopedEnv
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.LoadTestSetup
  alias AlterneraProxy.Testing.PipelineProbe
  alias AlterneraProxy.Testing.PipelineProfiles

  setup do
    ScopedEnv.put_test_override(:test_mode_enabled, true)
    %{tenant_id: create_tenant().id}
  end

  test "the Load Test tenant's reset disables the pipeline profile and leaves the tenant interpreted" do
    tenant_id = create_tenant(%{name: "Load Test"}).id

    assert {:ok, %{pipeline_ids: [_ | _], compiled_version: version}} =
             PipelineProfiles.install(tenant_id, "transform:full", "compiled")

    assert is_integer(version)

    assert {:ok, _tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)

    pipelines = Ash.read!(Pipeline, actor: SystemActor.new(), tenant: tenant_id)
    assert pipelines != []
    assert Enum.all?(pipelines, &(&1.enabled == false))

    refute Ash.get!(AlterneraProxy.Accounts.Tenant, tenant_id, authorize?: false).body_transformations_enabled

    assert match?({:ok, %{active_version: nil}}, Storage.get_compilation_status(tenant_id)) or
             match?({:error, _}, Storage.get_compilation_status(tenant_id))
  end

  test "reset_tenant_settings/1 on a tenant without a profile still resets", %{
    tenant_id: tenant_id
  } do
    assert {:ok, _tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)
    assert Ash.read!(Pipeline, actor: SystemActor.new(), tenant: tenant_id) == []
  end

  # The held-bytes budget is the whole instance's: resetting a tenant that
  # is not the Load Test tenant must leave a cut limit alone.
  test "another tenant's reset leaves the held-bytes budget alone",
       %{tenant_id: tenant_id} do
    {:ok, before} = PipelineProbe.set_budget_limit(12_345)

    try do
      assert {:ok, _tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)
      assert PipelineProbe.held_bytes().limit_bytes == 12_345
    after
      PipelineProbe.set_budget_limit(before)
    end
  end
end
