defmodule AlterneraProxy.Pipelines.PipelinePolicyTest do
  @moduledoc """
  Authorization tests for `AlterneraProxy.Pipelines.Pipeline`'s
  create/update/destroy policies.

  Before this fix, ANY enabled membership (including `log_viewer`) could
  create, update and destroy pipelines — the `:create` policy accepted
  any `ActorTenantMembership` (no `:roles` filter) and the `:update`/
  `:destroy` policy accepted any `relates_to_actor_via([:tenant,
  :memberships, :user])` (which does not look at role at all). Pipeline writes
  are meant to require `tenant_admin`, the same floor already enforced for
  API-key actors (`ApiKeyInsufficientRole`) and for the MCP pipeline tools
  (`Mcp.PipelinesTools`) and for compiling/activating pipeline versions
  (`CompilationStatus`, `CompiledModule`). Reads stay open to every role.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    %{tenant: create_tenant()}
  end

  # A member of `tenant` in `role`, as a session (non-API-key) actor.
  defp member(tenant, role) do
    user = create_user()
    create_membership(user, tenant, role)
    user
  end

  # A tenant_admin member whose membership has since been disabled.
  defp disabled_member(tenant) do
    user = create_user()
    membership = create_membership(user, tenant, "tenant_admin")

    {:ok, _} =
      membership
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update(authorize?: false, tenant: tenant.id)

    user
  end

  # A super admin with no membership in `tenant` at all — the licensed
  # bypass must be what grants (or refuses) access, not a membership row.
  defp super_admin, do: create_user(%{is_super_admin: true})

  # config/test.exs defaults `pro: true, pro_edition: true`, so
  # `super_admin_bypass` is ON by default in this suite. "Unlicensed" tests
  # must switch it off explicitly rather than relying on the ambient state.
  defp disable_super_admin_bypass! do
    AlterneraProxy.Licensing.put_test_override(:pro, false)
    AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: false})
  end

  defp create_attrs(tenant, overrides) do
    Map.merge(
      %{
        tenant_id: tenant.id,
        name: "Policy Test Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "policy-test.example.com",
        priority: 100
      },
      overrides
    )
  end

  defp create_as(tenant, actor, overrides \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(:create, create_attrs(tenant, overrides),
      tenant: tenant.id,
      actor: actor
    )
    |> Ash.create(tenant: tenant.id, actor: actor)
  end

  defp update_as(pipeline, actor, params \\ %{name: "Renamed by policy test"}) do
    pipeline
    |> Ash.Changeset.for_update(:update, params, tenant: pipeline.tenant_id, actor: actor)
    |> Ash.update(tenant: pipeline.tenant_id, actor: actor)
  end

  defp destroy_as(pipeline, actor) do
    pipeline
    |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: pipeline.tenant_id, actor: actor)
    |> Ash.destroy(tenant: pipeline.tenant_id, actor: actor)
  end

  defp forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  defp forbidden?(_), do: false

  describe "create policy" do
    test "log_viewer is refused", %{tenant: tenant} do
      assert forbidden?(create_as(tenant, member(tenant, "log_viewer")))
    end

    test "test_admin is refused", %{tenant: tenant} do
      assert forbidden?(create_as(tenant, member(tenant, "test_admin")))
    end

    test "tenant_admin is allowed", %{tenant: tenant} do
      assert {:ok, %Pipeline{}} = create_as(tenant, member(tenant, "tenant_admin"))
    end

    test "a disabled tenant_admin membership is refused", %{tenant: tenant} do
      assert forbidden?(create_as(tenant, disabled_member(tenant)))
    end

    test "a licensed super admin is allowed even with no membership", %{tenant: tenant} do
      AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})

      assert {:ok, %Pipeline{}} = create_as(tenant, super_admin())
    end

    test "an unlicensed super admin with no membership is refused", %{tenant: tenant} do
      disable_super_admin_bypass!()

      assert forbidden?(create_as(tenant, super_admin()))
    end

    test "a membership in a different tenant is refused", %{tenant: tenant} do
      other_tenant = create_tenant()
      user = member(other_tenant, "tenant_admin")

      assert forbidden?(create_as(tenant, user))
    end
  end

  describe "update policy" do
    setup %{tenant: tenant} do
      %{pipeline: insert_pipeline(%{tenant_id: tenant.id})}
    end

    test "log_viewer is refused", %{tenant: tenant, pipeline: pipeline} do
      assert forbidden?(update_as(pipeline, member(tenant, "log_viewer")))
    end

    test "test_admin is refused", %{tenant: tenant, pipeline: pipeline} do
      assert forbidden?(update_as(pipeline, member(tenant, "test_admin")))
    end

    test "tenant_admin is allowed", %{tenant: tenant, pipeline: pipeline} do
      assert {:ok, %Pipeline{name: "Renamed by policy test"}} =
               update_as(pipeline, member(tenant, "tenant_admin"))
    end

    test "a disabled tenant_admin membership is refused", %{tenant: tenant, pipeline: pipeline} do
      assert forbidden?(update_as(pipeline, disabled_member(tenant)))
    end

    test "a licensed super admin is allowed even with no membership", %{pipeline: pipeline} do
      AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})

      assert {:ok, %Pipeline{}} = update_as(pipeline, super_admin())
    end

    test "an unlicensed super admin with no membership is refused", %{pipeline: pipeline} do
      disable_super_admin_bypass!()

      assert forbidden?(update_as(pipeline, super_admin()))
    end
  end

  describe "destroy policy" do
    setup %{tenant: tenant} do
      %{pipeline: insert_pipeline(%{tenant_id: tenant.id})}
    end

    test "log_viewer is refused", %{tenant: tenant, pipeline: pipeline} do
      assert forbidden?(destroy_as(pipeline, member(tenant, "log_viewer")))
    end

    test "test_admin is refused", %{tenant: tenant, pipeline: pipeline} do
      assert forbidden?(destroy_as(pipeline, member(tenant, "test_admin")))
    end

    test "tenant_admin is allowed", %{tenant: tenant, pipeline: pipeline} do
      assert :ok = destroy_as(pipeline, member(tenant, "tenant_admin"))
    end

    test "a disabled tenant_admin membership is refused", %{tenant: tenant, pipeline: pipeline} do
      assert forbidden?(destroy_as(pipeline, disabled_member(tenant)))
    end

    test "a licensed super admin is allowed even with no membership", %{pipeline: pipeline} do
      AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})

      assert :ok = destroy_as(pipeline, super_admin())
    end

    test "an unlicensed super admin with no membership is refused", %{pipeline: pipeline} do
      disable_super_admin_bypass!()

      assert forbidden?(destroy_as(pipeline, super_admin()))
    end
  end

  describe "read policy is unchanged — open to every tenant role" do
    setup %{tenant: tenant} do
      %{pipeline: insert_pipeline(%{tenant_id: tenant.id})}
    end

    test "log_viewer can read pipelines", %{tenant: tenant, pipeline: pipeline} do
      user = member(tenant, "log_viewer")

      assert {:ok, %Pipeline{}} =
               Ash.get(Pipeline, pipeline.id, tenant: tenant.id, actor: user)
    end

    test "test_admin can read pipelines", %{tenant: tenant, pipeline: pipeline} do
      user = member(tenant, "test_admin")

      assert {:ok, %Pipeline{}} =
               Ash.get(Pipeline, pipeline.id, tenant: tenant.id, actor: user)
    end

    test "tenant_admin can read pipelines", %{tenant: tenant, pipeline: pipeline} do
      user = member(tenant, "tenant_admin")

      assert {:ok, %Pipeline{}} =
               Ash.get(Pipeline, pipeline.id, tenant: tenant.id, actor: user)
    end
  end

  describe "API key actor behaviour is unchanged" do
    setup %{tenant: tenant} do
      %{pipeline: insert_pipeline(%{tenant_id: tenant.id})}
    end

    test "a tenant_admin API key can create, update and destroy", %{
      tenant: tenant,
      pipeline: pipeline
    } do
      creator = member_with_key(tenant, :tenant_admin)
      assert {:ok, %Pipeline{}} = create_as(tenant, creator)

      writer = member_with_key(tenant, :tenant_admin)
      assert {:ok, %Pipeline{}} = update_as(pipeline, writer)
      assert :ok = destroy_as(pipeline, writer)
    end

    test "a log_viewer API key is refused for create, update and destroy", %{
      tenant: tenant,
      pipeline: pipeline
    } do
      user = member_with_key(tenant, :log_viewer)

      assert forbidden?(create_as(tenant, user))
      assert forbidden?(update_as(pipeline, user))
      assert forbidden?(destroy_as(pipeline, user))
    end

    test "a test_admin API key is refused for create, update and destroy", %{
      tenant: tenant,
      pipeline: pipeline
    } do
      user = member_with_key(tenant, :test_admin)

      assert forbidden?(create_as(tenant, user))
      assert forbidden?(update_as(pipeline, user))
      assert forbidden?(destroy_as(pipeline, user))
    end
  end
end
