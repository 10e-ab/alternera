defmodule AlterneraProxy.Accounts.ProxyUserGrantTest do
  @moduledoc """
  `pipelines_may_act_as` is the grant that lets a pipeline's Request step call
  the forward side as a proxy user. Only a tenant admin may change it;
  `granted_proxy_users/1` and `fetch_granted_proxy_user/2` are the reads the
  Request plugin makes.

  Proxy users are not part of the export/import archive (it carries a
  tenant's settings, pipelines, tests and variables, never credentials), so
  the grant has no export to test.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ProxyUser

  setup do
    tenant = create_tenant()

    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    tester = create_user(%{})
    create_membership(tester, tenant, "test_admin")

    %{tenant: tenant, admin: admin, tester: tester, user: create_proxy_user(tenant)}
  end

  defp update(user, attrs, actor, tenant) do
    user
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(actor: actor, tenant: tenant.id)
  end

  describe "the attribute" do
    test "is false by default", %{user: user} do
      assert user.pipelines_may_act_as == false
    end

    test "a tenant admin can grant and revoke it", ctx do
      assert {:ok, %{pipelines_may_act_as: true} = granted} =
               update(ctx.user, %{pipelines_may_act_as: true}, ctx.admin, ctx.tenant)

      assert Ash.get!(ProxyUser, ctx.user.id, authorize?: false).pipelines_may_act_as == true

      assert {:ok, %{pipelines_may_act_as: false}} =
               update(granted, %{pipelines_may_act_as: false}, ctx.admin, ctx.tenant)
    end

    test "a tenant admin can set it on create", ctx do
      assert {:ok, %{pipelines_may_act_as: true}} =
               ProxyUser
               |> Ash.Changeset.for_create(:create, %{
                 tenant_id: ctx.tenant.id,
                 display_name: "granted",
                 pipelines_may_act_as: true
               })
               |> Ash.create(actor: ctx.admin, tenant: ctx.tenant.id)
    end

    test "a test admin cannot grant it, on update or create", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               update(ctx.user, %{pipelines_may_act_as: true}, ctx.tester, ctx.tenant)

      assert {:error, %Ash.Error.Forbidden{}} =
               ProxyUser
               |> Ash.Changeset.for_create(:create, %{
                 tenant_id: ctx.tenant.id,
                 display_name: "sneaky",
                 pipelines_may_act_as: true
               })
               |> Ash.create(actor: ctx.tester, tenant: ctx.tenant.id)

      refute Ash.get!(ProxyUser, ctx.user.id, authorize?: false).pipelines_may_act_as
    end

    test "a test admin cannot revoke it either", ctx do
      granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})

      assert {:error, %Ash.Error.Forbidden{}} =
               update(granted, %{pipelines_may_act_as: false}, ctx.tester, ctx.tenant)
    end

    test "a test admin can still edit the rest of the user", ctx do
      granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})

      assert {:ok, %{display_name: "renamed", pipelines_may_act_as: true}} =
               update(granted, %{display_name: "renamed"}, ctx.tester, ctx.tenant)
    end
  end

  describe "granted_proxy_users/1" do
    test "lists the active granted users of the tenant only", ctx do
      granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})
      _not_granted = ctx.user
      _inactive = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true, active: false})

      other = create_tenant()
      _foreign = create_proxy_user(other, %{pipelines_may_act_as: true})

      assert [%{id: id}] = ProxyUser.granted_proxy_users(ctx.tenant.id)
      assert id == granted.id
    end

    test "is empty for a tenant with no grants and for a nil tenant", ctx do
      assert ProxyUser.granted_proxy_users(ctx.tenant.id) == []
      assert ProxyUser.granted_proxy_users(nil) == []
    end
  end

  describe "fetch_granted_proxy_user/2" do
    test "returns the user while it is active and granted", ctx do
      granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})

      assert {:ok, %{id: id, tenant_id: tenant_id}} =
               ProxyUser.fetch_granted_proxy_user(ctx.tenant.id, granted.id)

      assert id == granted.id
      assert tenant_id == ctx.tenant.id
    end

    test "is not_found once the grant is revoked", ctx do
      granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})
      assert {:ok, _} = ProxyUser.fetch_granted_proxy_user(ctx.tenant.id, granted.id)

      {:ok, _} = update(granted, %{pipelines_may_act_as: false}, ctx.admin, ctx.tenant)

      assert {:error, :not_found} = ProxyUser.fetch_granted_proxy_user(ctx.tenant.id, granted.id)
    end

    test "is not_found for an ungranted or inactive user, another tenant's user, an unknown id and nils",
         ctx do
      inactive = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true, active: false})
      foreign = create_proxy_user(create_tenant(), %{pipelines_may_act_as: true})

      for id <- [ctx.user.id, inactive.id, foreign.id, Ecto.UUID.generate(), nil] do
        assert {:error, :not_found} = ProxyUser.fetch_granted_proxy_user(ctx.tenant.id, id)
      end

      granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})
      assert {:error, :not_found} = ProxyUser.fetch_granted_proxy_user(nil, granted.id)
    end
  end

  # The read for a call made as the user an exchange signed in as (an Async
  # step's run): no grant needed, the rest as `fetch_granted_proxy_user/2`.
  describe "fetch_active_proxy_user/2" do
    test "returns an active user of the tenant, granted or not", ctx do
      granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})

      for user <- [ctx.user, granted] do
        assert {:ok, %{id: id}} = ProxyUser.fetch_active_proxy_user(ctx.tenant.id, user.id)
        assert id == user.id
      end
    end

    test "is not_found for an inactive user, another tenant's user, an unknown id and nils",
         ctx do
      inactive = create_proxy_user(ctx.tenant, %{active: false})
      foreign = create_proxy_user(create_tenant())

      for id <- [inactive.id, foreign.id, Ecto.UUID.generate(), nil] do
        assert {:error, :not_found} = ProxyUser.fetch_active_proxy_user(ctx.tenant.id, id)
      end

      assert {:error, :not_found} = ProxyUser.fetch_active_proxy_user(nil, ctx.user.id)
    end
  end
end
