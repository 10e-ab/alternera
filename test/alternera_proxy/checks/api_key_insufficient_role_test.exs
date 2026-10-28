defmodule AlterneraProxy.Checks.ApiKeyInsufficientRoleTest do
  @moduledoc """
  `ApiKeyInsufficientRole.match?/3` is `not ApiKeyRole.match?/3` for a
  key-bearing actor, and always `false` (never forbid) for a session actor —
  see `ApiKeyRoleTest` for the effective-role judgment itself; this file
  pins the forbid polarity and the session passthrough this check exists for.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3, with_api_key: 2]

  alias AlterneraProxy.Checks.ApiKeyInsufficientRole
  alias AlterneraProxy.Licensing

  setup do
    %{tenant: create_tenant(%{})}
  end

  defp subject(tenant_id), do: %{subject: %{tenant: tenant_id}}

  describe "match?/3 — forbids an API-key actor below the bar" do
    test "log_viewer is insufficient when only tenant_admin is allowed", %{tenant: tenant} do
      user = create_user(%{})
      create_membership(user, tenant, "log_viewer")
      actor = with_api_key(user, :log_viewer)

      assert ApiKeyInsufficientRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end

    test "a demoted membership is insufficient even though the key still says tenant_admin", %{
      tenant: tenant
    } do
      user = create_user(%{})
      create_membership(user, tenant, "log_viewer")
      actor = with_api_key(user, :tenant_admin)

      assert ApiKeyInsufficientRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end
  end

  describe "match?/3 — does not forbid a qualifying API-key actor" do
    test "tenant_admin is sufficient for tenant_admin", %{tenant: tenant} do
      user = create_user(%{})
      create_membership(user, tenant, "tenant_admin")
      actor = with_api_key(user, :tenant_admin)

      refute ApiKeyInsufficientRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end

    test "a licensed super_admin key always passes", %{tenant: tenant} do
      admin = create_user(%{is_super_admin: true})
      actor = with_api_key(admin, :super_admin)
      Licensing.put_test_override(:features, %{super_admin_bypass: true})

      refute ApiKeyInsufficientRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end

    test "an unlicensed super_admin key is NOT exempt", %{tenant: tenant} do
      admin = create_user(%{is_super_admin: true})
      create_membership(admin, tenant, "log_viewer")
      actor = with_api_key(admin, :super_admin)
      Licensing.put_test_override(:features, %{super_admin_bypass: false})

      assert ApiKeyInsufficientRole.match?(actor, subject(tenant.id), roles: [:tenant_admin])
    end
  end

  describe "match?/3 — no API key (session user) is never forbidden" do
    test "a session actor below the bar is not forbidden by this check", %{tenant: tenant} do
      user = create_user(%{})
      create_membership(user, tenant, "log_viewer")
      refute ApiKeyInsufficientRole.match?(user, subject(tenant.id), roles: [:tenant_admin])
    end

    test "actor with nil metadata returns false" do
      refute ApiKeyInsufficientRole.match?(%{__metadata__: nil}, %{subject: %{}},
               roles: [:tenant_admin]
             )
    end

    test "nil actor returns false" do
      refute ApiKeyInsufficientRole.match?(nil, %{subject: %{}}, roles: [:tenant_admin])
    end
  end

  describe "describe/1" do
    test "returns human-readable string with single role" do
      result = ApiKeyInsufficientRole.describe(roles: :tenant_admin)
      assert result =~ "tenant_admin"
    end

    test "returns human-readable string listing multiple roles" do
      result = ApiKeyInsufficientRole.describe(roles: [:tenant_admin, :test_admin])
      assert result =~ "tenant_admin"
      assert result =~ "test_admin"
    end
  end
end
