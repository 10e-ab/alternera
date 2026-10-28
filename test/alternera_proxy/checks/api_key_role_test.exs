defmodule AlterneraProxy.Checks.ApiKeyRoleTest do
  @moduledoc """
  `ApiKeyRole.match?/3` judges an API-key actor's EFFECTIVE role
  (`AlterneraProxy.Accounts.EffectiveRole`) in the tenant
  `AlterneraProxy.Checks.PolicyContext` reads off `context.subject.tenant` —
  the lower of the key's own role and the user's CURRENT membership role —
  with no resolvable tenant, the key's own stored role (a `:super_admin` key
  still needs the licensed bypass). This used to read only the key's stored
  role everywhere, which let a key outlive a demotion, a disabled
  membership, a removed membership or a lapsed licence; `EffectiveRoleTest`
  and `MaskingAccessTest` cover that judgment in full, this file pins the
  wiring: which tenant this check asks about, and the tenant-less fallback
  Observatory and the installation-wide MCP tools depend on.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3, with_api_key: 2]

  alias AlterneraProxy.Checks.ApiKeyRole
  alias AlterneraProxy.Licensing

  setup do
    %{tenant: create_tenant(%{})}
  end

  defp subject(tenant_id), do: %{subject: %{tenant: tenant_id}}

  describe "match?/3 with a resolvable tenant" do
    test "true when the actor's effective role qualifies", %{tenant: tenant} do
      user = create_user(%{})
      create_membership(user, tenant, "tenant_admin")
      actor = with_api_key(user, :tenant_admin)

      assert ApiKeyRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end

    test "false when the key outranks a lower current membership (a demotion)", %{tenant: tenant} do
      user = create_user(%{})
      create_membership(user, tenant, "log_viewer")
      actor = with_api_key(user, :tenant_admin)

      refute ApiKeyRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end

    test "false when the membership is disabled", %{tenant: tenant} do
      user = create_user(%{})

      user
      |> create_membership(tenant, "tenant_admin")
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update!(authorize?: false)

      actor = with_api_key(user, :tenant_admin)
      refute ApiKeyRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end

    test "a super_admin key needs its user's licensed bypass", %{tenant: tenant} do
      admin = create_user(%{is_super_admin: true})
      actor = with_api_key(admin, :super_admin)

      Licensing.put_test_override(:features, %{super_admin_bypass: false})
      refute ApiKeyRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])

      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      assert ApiKeyRole.match?(actor, subject(tenant.id), roles: [:log_viewer])
    end

    test "the tenant argument comes from context.subject.tenant, not the key's own tenant_id", %{
      tenant: tenant
    } do
      other_tenant = create_tenant(%{})
      user = create_user(%{})
      create_membership(user, tenant, "tenant_admin")
      # The key names `other_tenant`, but the action runs against `tenant`.
      actor = %{
        user
        | __metadata__: %{api_key: %{role: :tenant_admin, tenant_id: other_tenant.id}}
      }

      assert ApiKeyRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
      refute ApiKeyRole.match?(actor, subject(other_tenant.id), roles: [:tenant_admin])
    end
  end

  describe "match?/3 with no resolvable tenant (installation-wide actions)" do
    test "an ordinary role passes on the key's own stored role alone" do
      # No real user, no membership: exactly what Observatory's tenant-less
      # tools pass today — the key's role is all there is to ask about.
      actor = %{__metadata__: %{api_key: %{role: :log_viewer}}}
      assert ApiKeyRole.match?(actor, %{subject: %{}}, roles: [:tenant_admin, :log_viewer])
      refute ApiKeyRole.match?(actor, %{subject: %{}}, roles: [:tenant_admin])
    end

    test "a super_admin key still needs the licensed bypass" do
      admin = create_user(%{is_super_admin: true})
      actor = with_api_key(admin, :super_admin)

      Licensing.put_test_override(:features, %{super_admin_bypass: false})
      refute ApiKeyRole.match?(actor, %{subject: %{}}, roles: [:log_viewer])

      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      assert ApiKeyRole.match?(actor, %{subject: %{}}, roles: [:log_viewer])
    end

    test "a bare-map super_admin key (no real user) never passes: no licence to hold" do
      actor = %{__metadata__: %{api_key: %{role: :super_admin}}}
      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      refute ApiKeyRole.match?(actor, %{subject: %{}}, roles: [:log_viewer])
    end
  end

  describe "match?/3 — no key, no actor" do
    test "false for a session actor (no api_key in metadata)", %{tenant: tenant} do
      user = create_user(%{})
      create_membership(user, tenant, "tenant_admin")
      refute ApiKeyRole.match?(user, subject(tenant.id), roles: [:tenant_admin])
    end

    test "false when actor is nil" do
      refute ApiKeyRole.match?(nil, %{subject: %{}}, roles: [:tenant_admin])
    end
  end

  describe "describe/1" do
    test "returns human-readable string with single role" do
      result = ApiKeyRole.describe(roles: :tenant_admin)
      assert result =~ "tenant_admin"
    end

    test "returns human-readable string listing multiple roles" do
      result = ApiKeyRole.describe(roles: [:tenant_admin, :test_admin])
      assert result =~ "tenant_admin"
      assert result =~ "test_admin"
    end
  end
end
