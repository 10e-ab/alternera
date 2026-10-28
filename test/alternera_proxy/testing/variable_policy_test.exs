defmodule AlterneraProxy.Testing.VariablePolicyTest do
  @moduledoc """
  Authorization tests for the `AlterneraProxy.Testing.Variable` create policy.

  Asserts that the policy actually denies callers without a tenant_admin or
  test_admin membership — guarding against a regression that would silently
  re-open `authorize_if always()`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Checks.ActorTenantMembership
  alias AlterneraProxy.Testing.Variable

  describe "Variable :create policy" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      {:ok, tenant: tenant}
    end

    test "allows tenant_admin to create variables", %{tenant: tenant} do
      user = AlterneraProxy.TestHelpers.create_user()
      AlterneraProxy.TestHelpers.create_membership(user, tenant, "tenant_admin")

      assert {:ok, _var} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "OK_TENANT_ADMIN", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: user
               )
               |> Ash.create(tenant: tenant.id, actor: user)
    end

    test "allows test_admin to create variables", %{tenant: tenant} do
      user = AlterneraProxy.TestHelpers.create_user()
      AlterneraProxy.TestHelpers.create_membership(user, tenant, "test_admin")

      assert {:ok, _var} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "OK_TEST_ADMIN", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: user
               )
               |> Ash.create(tenant: tenant.id, actor: user)
    end

    test "denies log_viewer membership", %{tenant: tenant} do
      user = AlterneraProxy.TestHelpers.create_user()
      AlterneraProxy.TestHelpers.create_membership(user, tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "FORBIDDEN_LOG_VIEWER", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: user
               )
               |> Ash.create(tenant: tenant.id, actor: user)
    end

    test "denies user with no membership in this tenant", %{tenant: tenant} do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant()
      user = AlterneraProxy.TestHelpers.create_user()
      # Membership in a different tenant — should not grant access here.
      AlterneraProxy.TestHelpers.create_membership(user, other_tenant, "tenant_admin")

      assert {:error, %Ash.Error.Forbidden{}} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "FORBIDDEN_OTHER_TENANT", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: user
               )
               |> Ash.create(tenant: tenant.id, actor: user)
    end

    test "denies disabled tenant_admin membership", %{tenant: tenant} do
      user = AlterneraProxy.TestHelpers.create_user()
      membership = AlterneraProxy.TestHelpers.create_membership(user, tenant, "tenant_admin")

      # Disable the membership — the role is still tenant_admin, but the
      # membership should not grant access.
      {:ok, _} =
        membership
        |> Ash.Changeset.for_update(:update, %{disabled: true})
        |> Ash.update(authorize?: false, tenant: tenant.id)

      assert {:error, %Ash.Error.Forbidden{}} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "FORBIDDEN_DISABLED_MEMBER", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: user
               )
               |> Ash.create(tenant: tenant.id, actor: user)
    end

    test "denies non-User actor (e.g. API key struct)", %{tenant: tenant} do
      # The check's final fallthrough denies any actor that isn't a
      # AlterneraProxy.Accounts.User. API keys arrive at the resource as a
      # User actor with __metadata__[:api_key] set (see ApiKey.SignInWithApiKey),
      # so this asserts the defensive denial for actors that *aren't* User.
      api_key_actor = %AlterneraProxy.Accounts.ApiKey{id: Ecto.UUID.generate()}

      assert {:error, %Ash.Error.Forbidden{}} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "FORBIDDEN_API_KEY_ACTOR", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: api_key_actor
               )
               |> Ash.create(tenant: tenant.id, actor: api_key_actor)
    end

    test "denies nil actor", %{tenant: tenant} do
      assert {:error, %Ash.Error.Forbidden{}} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "FORBIDDEN_NIL_ACTOR", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: nil
               )
               |> Ash.create(tenant: tenant.id, actor: nil)
    end

    test "ActorTenantMembership raises on misuse with non-changeset context", %{tenant: tenant} do
      # Direct test of the check's defensive guard: if the check is ever
      # mistakenly used in a :read policy, the context has :query instead
      # of :changeset and we want it to fail loudly, not silently deny.
      user = AlterneraProxy.TestHelpers.create_user()
      AlterneraProxy.TestHelpers.create_membership(user, tenant, "tenant_admin")

      assert_raise ArgumentError, ~r/only supports create actions/, fn ->
        ActorTenantMembership.match?(
          user,
          %{query: :stub_not_a_changeset},
          roles: [:tenant_admin]
        )
      end
    end

    test "ActorTenantMembership raises on unknown role atom", %{tenant: tenant} do
      user = AlterneraProxy.TestHelpers.create_user()
      AlterneraProxy.TestHelpers.create_membership(user, tenant, "tenant_admin")

      changeset =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "TEST", value: "v", is_global: true},
          tenant: tenant.id,
          actor: user
        )

      assert_raise ArgumentError, ~r/unknown role.*:bogus_role/, fn ->
        ActorTenantMembership.match?(
          user,
          %{changeset: changeset},
          roles: [:bogus_role]
        )
      end
    end

    test "ActorTenantMembership raises on empty :roles list", %{tenant: tenant} do
      user = AlterneraProxy.TestHelpers.create_user()
      AlterneraProxy.TestHelpers.create_membership(user, tenant, "tenant_admin")

      changeset =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "TEST", value: "v", is_global: true},
          tenant: tenant.id,
          actor: user
        )

      assert_raise ArgumentError, ~r/cannot be an empty list/, fn ->
        ActorTenantMembership.match?(
          user,
          %{changeset: changeset},
          roles: []
        )
      end
    end

    test "super_admin bypass still permits create", %{tenant: tenant} do
      user = AlterneraProxy.TestHelpers.create_user(%{is_super_admin: true})

      assert {:ok, _var} =
               Variable
               |> Ash.Changeset.for_create(
                 :create,
                 %{key: "OK_SUPER_ADMIN", value: "v", is_global: true},
                 tenant: tenant.id,
                 actor: user
               )
               |> Ash.create(tenant: tenant.id, actor: user)
    end
  end
end
