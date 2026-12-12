defmodule Alternera.Proxy.ClientGroupsTest do
  @moduledoc """
  A client's groups and the `client_group` condition that reads them where pipelines run.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Matching
  alias Alternera.Matching.Conditions
  alias Alternera.Pipelines.Condition
  alias Alternera.Proxy.ClientGroups
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    {:ok, tenant: tenant, admin: admin}
  end

  defp update_as(user, actor, tenant, attrs) do
    user
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant.id)
    |> Ash.update(actor: actor, authorize?: true, tenant: tenant.id)
  end

  describe "Client.groups" do
    test "defaults to none", %{tenant: tenant} do
      assert TestHelpers.create_client(tenant).groups == []
    end

    test "a tenant admin sets them", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_client(tenant)

      assert {:ok, updated} = update_as(user, admin, tenant, %{groups: ["partners", "ops.eu"]})
      assert updated.groups == ["partners", "ops.eu"]
    end

    test "a name in another form is refused", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_client(tenant)

      for bad <- ["Partners", "-x", "a b", String.duplicate("a", 65), ""] do
        assert {:error, %Ash.Error.Invalid{}} = update_as(user, admin, tenant, %{groups: [bad]}),
               "expected #{inspect(bad)} to be refused"
      end
    end

    test "at most 32", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_client(tenant)
      groups = for i <- 1..33, do: "g#{i}"

      assert {:error, %Ash.Error.Invalid{}} = update_as(user, admin, tenant, %{groups: groups})
    end
  end

  describe "stamp/1" do
    test "puts the client's groups into auth_info", %{tenant: tenant} do
      user = TestHelpers.create_client(tenant, %{groups: ["partners"]})

      stamped = ClientGroups.stamp(%{auth_info: %{client_id: user.id}})

      assert stamped.auth_info.groups == ["partners"]
      assert Matching.request_client_groups(stamped) == ["partners"]
    end

    test "a request with no client has none" do
      assert ClientGroups.stamp(%{auth_info: %{method: :reverse_site}}).auth_info.groups == []
      assert ClientGroups.stamp(%{auth_info: %{client_id: nil}}).auth_info.groups == []
      assert ClientGroups.stamp(%{method: "GET"}) == %{method: "GET"}
    end

    test "an unknown client has none" do
      stamped = ClientGroups.stamp(%{auth_info: %{client_id: Ecto.UUID.generate()}})
      assert stamped.auth_info.groups == []
    end

    test "an already stamped request is left as it is" do
      request = %{auth_info: %{client_id: Ecto.UUID.generate(), groups: ["kept"]}}
      assert ClientGroups.stamp(request) == request
    end

    test "a change to the user applies on the next request", %{tenant: tenant, admin: admin} do
      user = TestHelpers.create_client(tenant, %{groups: ["partners"]})
      assert ClientGroups.groups_for(user.id) == ["partners"]

      {:ok, _} = update_as(user, admin, tenant, %{groups: ["ops"]})

      assert ClientGroups.groups_for(user.id) == ["ops"]
    end
  end

  describe "the client_group condition" do
    defp request(groups), do: %{auth_info: %{client_id: "u", groups: groups}}

    test "holds when the client is in the group" do
      condition = %{"type" => "client_group", "value" => "partners"}

      assert {:match, %{client_group: %{expected: "partners"}}} =
               Conditions.evaluate(condition, request(["ops", "partners"]))

      assert :no_match = Conditions.evaluate(condition, request(["ops"]))
      assert :no_match = Conditions.evaluate(condition, %{auth_info: %{client_id: "u"}})
      assert :no_match = Conditions.evaluate(condition, %{})
    end

    test "negated, holds when the client is not in the group" do
      condition = %{"type" => "client_group", "value" => "partners", "negate" => true}

      assert :no_match = Conditions.evaluate(condition, request(["partners"]))
      assert {:match, _} = Conditions.evaluate(condition, request([]))
    end

    test "a blank value matches nothing" do
      assert :no_match =
               Conditions.evaluate(%{"type" => "client_group", "value" => ""}, request([""]))
    end

    test "a stored condition must name a group in the stored form" do
      ok = Condition.changeset(%Condition{}, %{"type" => "client_group", "value" => "partners"})
      assert ok.valid?

      for bad <- ["Partners", "", "a b"] do
        changeset = Condition.changeset(%Condition{}, %{"type" => "client_group", "value" => bad})
        refute changeset.valid?, "expected #{inspect(bad)} to be refused"
      end

      refused =
        Condition.changeset(%Condition{}, %{
          "type" => "client_group",
          "value" => "partners",
          "operator" => "contains"
        })

      refute refused.valid?
    end
  end
end
