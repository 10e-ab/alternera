defmodule Alternera.Mcp.SessionToolsDisabledTenantTest do
  @moduledoc """
  Disabled tenants are not selectable MCP contexts: `switch_tenant` refuses
  them, and `list_my_tenants` does not offer them (a tenant-scoped key whose
  tenant is disabled is told so instead of being shown a usable tenant).
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.ApiKey
  alias Alternera.Licensing
  alias Alternera.Mcp.SessionTools
  alias Alternera.TestHelpers

  # These actions are called here with no `tenant:` option (they run
  # installation-wide, not against one tenant), so `ApiKeyRole` judges a
  # `:super_admin` key by whether its user actually holds the licensed
  # super-admin bypass (`Alternera.Policies.SuperAdminCheck`), same as
  # every other super-admin path — a plain `role: :super_admin` key row is
  # not enough by itself, on a user that isn't flagged and licensed for it.
  setup do
    Licensing.put_test_override(:features, %{super_admin_bypass: true})
    :ok
  end

  defp disable!(tenant) do
    Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)
  end

  defp actor_with_key(user, role, key_attrs \\ %{}) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            user_id: user.id,
            name: "test key #{System.unique_integer([:positive])}",
            role: role,
            expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
          },
          key_attrs
        ),
        authorize?: false
      )
      |> Ash.create()

    %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, api_key)}
  end

  # The session store is one ETS table for the whole VM, and a session id
  # stays with the user who first switched it: a fixed id would be owned by
  # an earlier test's user, so every call gets an id of its own.
  defp run_action(action, args, actor) do
    context = %{session_id: "test-session-#{System.unique_integer([:positive])}"}

    SessionTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, context: context)
    |> Ash.run_action()
  end

  describe "switch_tenant" do
    test "refuses a disabled tenant" do
      tenant = TestHelpers.create_tenant()
      user = TestHelpers.create_user(%{is_super_admin: true})
      TestHelpers.create_membership(user, tenant)
      actor = actor_with_key(user, :super_admin)
      disable!(tenant)

      assert {:error, error} = run_action(:switch_tenant, %{tenant_id: tenant.id}, actor)
      assert Exception.message(error) =~ "is disabled"
    end

    test "still switches to an enabled tenant" do
      tenant = TestHelpers.create_tenant()
      user = TestHelpers.create_user(%{is_super_admin: true})
      TestHelpers.create_membership(user, tenant)
      actor = actor_with_key(user, :super_admin)

      assert {:ok, %{tenant_id: switched_id}} =
               run_action(:switch_tenant, %{tenant_id: tenant.id}, actor)

      assert switched_id == tenant.id
    end
  end

  describe "list_my_tenants" do
    test "a super admin key's listing omits disabled tenants" do
      enabled = TestHelpers.create_tenant()
      disabled = TestHelpers.create_tenant()
      user = TestHelpers.create_user(%{is_super_admin: true})
      TestHelpers.create_membership(user, enabled)
      TestHelpers.create_membership(user, disabled)
      actor = actor_with_key(user, :super_admin)
      disable!(disabled)

      assert {:ok, %{tenants: tenants, count: 1}} = run_action(:list_my_tenants, %{}, actor)
      assert [%{tenant_id: listed_id}] = tenants
      assert listed_id == enabled.id
    end

    test "a tenant-scoped key whose tenant is disabled is told so" do
      tenant = TestHelpers.create_tenant()
      user = TestHelpers.create_user()
      TestHelpers.create_membership(user, tenant)
      actor = actor_with_key(user, :tenant_admin, %{tenant_id: tenant.id})
      disable!(tenant)

      assert {:ok, %{tenants: [], count: 0, message: message}} =
               run_action(:list_my_tenants, %{}, actor)

      assert message =~ "disabled"
    end
  end
end
