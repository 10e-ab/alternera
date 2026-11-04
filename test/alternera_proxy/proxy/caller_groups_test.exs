defmodule AlterneraProxy.Proxy.CallerGroupsTest do
  @moduledoc """
  A proxy user's groups, the `client_auth` licence over them, and the
  `caller_group` condition that reads them where pipelines run.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Matching
  alias AlterneraProxy.Matching.Conditions
  alias AlterneraProxy.Pipelines.Condition
  alias AlterneraProxy.Proxy.CallerGroups
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    set_licence(true)
    {:ok, tenant: tenant, admin: admin}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
  end

  defp update_as(user, actor, tenant, attrs) do
    user
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant.id)
    |> Ash.update(actor: actor, authorize?: true, tenant: tenant.id)
  end

  describe "ProxyUser.groups" do
    test "defaults to none", %{tenant: tenant} do
      assert TestHelpers.create_proxy_user(tenant).groups == []
    end

    test "a tenant admin sets them under the licence", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_proxy_user(tenant)

      assert {:ok, updated} = update_as(user, admin, tenant, %{groups: ["partners", "ops.eu"]})
      assert updated.groups == ["partners", "ops.eu"]
    end

    test "a name in another form is refused", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_proxy_user(tenant)

      for bad <- ["Partners", "-x", "a b", String.duplicate("a", 65), ""] do
        assert {:error, %Ash.Error.Invalid{}} = update_as(user, admin, tenant, %{groups: [bad]}),
               "expected #{inspect(bad)} to be refused"
      end
    end

    test "at most 32", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_proxy_user(tenant)
      groups = for i <- 1..33, do: "g#{i}"

      assert {:error, %Ash.Error.Invalid{}} = update_as(user, admin, tenant, %{groups: groups})
    end

    test "without the licence setting them is forbidden", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_proxy_user(tenant)
      set_licence(false)

      assert {:error, %Ash.Error.Forbidden{}} =
               update_as(user, admin, tenant, %{groups: ["partners"]})
    end

    test "without the licence clearing them stays allowed", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_proxy_user(tenant, %{groups: ["partners"]})
      set_licence(false)

      assert {:ok, cleared} = update_as(user, admin, tenant, %{groups: []})
      assert cleared.groups == []
    end
  end

  describe "stamp/1" do
    test "puts the proxy user's groups into auth_info", %{tenant: tenant} do
      user = TestHelpers.create_proxy_user(tenant, %{groups: ["partners"]})

      stamped = CallerGroups.stamp(%{auth_info: %{proxy_user_id: user.id}})

      assert stamped.auth_info.groups == ["partners"]
      assert Matching.request_caller_groups(stamped) == ["partners"]
    end

    test "a request with no proxy user has none" do
      assert CallerGroups.stamp(%{auth_info: %{method: :reverse_site}}).auth_info.groups == []
      assert CallerGroups.stamp(%{auth_info: %{proxy_user_id: nil}}).auth_info.groups == []
      assert CallerGroups.stamp(%{method: "GET"}) == %{method: "GET"}
    end

    test "an unknown proxy user has none" do
      stamped = CallerGroups.stamp(%{auth_info: %{proxy_user_id: Ecto.UUID.generate()}})
      assert stamped.auth_info.groups == []
    end

    test "without the licence every caller has none", %{tenant: tenant} do
      user = TestHelpers.create_proxy_user(tenant, %{groups: ["partners"]})
      set_licence(false)

      assert CallerGroups.stamp(%{auth_info: %{proxy_user_id: user.id}}).auth_info.groups == []
    end

    test "an already stamped request is left as it is" do
      request = %{auth_info: %{proxy_user_id: Ecto.UUID.generate(), groups: ["kept"]}}
      assert CallerGroups.stamp(request) == request
    end

    test "a change to the user applies on the next request", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_proxy_user(tenant, %{groups: ["partners"]})
      assert CallerGroups.groups_for(user.id) == ["partners"]

      {:ok, _} = update_as(user, admin, tenant, %{groups: ["ops"]})

      assert CallerGroups.groups_for(user.id) == ["ops"]
    end
  end

  describe "the caller_group condition" do
    defp request(groups), do: %{auth_info: %{proxy_user_id: "u", groups: groups}}

    test "holds when the caller is in the group" do
      condition = %{"type" => "caller_group", "value" => "partners"}

      assert {:match, %{caller_group: %{expected: "partners"}}} =
               Conditions.evaluate(condition, request(["ops", "partners"]))

      assert :no_match = Conditions.evaluate(condition, request(["ops"]))
      assert :no_match = Conditions.evaluate(condition, %{auth_info: %{proxy_user_id: "u"}})
      assert :no_match = Conditions.evaluate(condition, %{})
    end

    test "negated, holds when the caller is not in the group" do
      condition = %{"type" => "caller_group", "value" => "partners", "negate" => true}

      assert :no_match = Conditions.evaluate(condition, request(["partners"]))
      assert {:match, _} = Conditions.evaluate(condition, request([]))
    end

    test "a blank value matches nothing" do
      assert :no_match =
               Conditions.evaluate(%{"type" => "caller_group", "value" => ""}, request([""]))
    end

    test "a stored condition must name a group in the stored form" do
      ok = Condition.changeset(%Condition{}, %{"type" => "caller_group", "value" => "partners"})
      assert ok.valid?

      for bad <- ["Partners", "", "a b"] do
        changeset = Condition.changeset(%Condition{}, %{"type" => "caller_group", "value" => bad})
        refute changeset.valid?, "expected #{inspect(bad)} to be refused"
      end

      refused =
        Condition.changeset(%Condition{}, %{
          "type" => "caller_group",
          "value" => "partners",
          "operator" => "contains"
        })

      refute refused.valid?
    end
  end
end
