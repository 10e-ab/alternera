defmodule AlterneraProxy.PaperTrail.TestVersioningTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers
  require Ash.Query

  alias AlterneraProxy.Testing.Test, as: TestResource
  alias AlterneraProxy.Testing.Test.Version, as: TestVersion

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
  end

  describe "create action" do
    test "creates a version record on test creation", %{tenant: tenant, user: user} do
      {:ok, test} = create_test(tenant, user, %{name: "My Mock"})

      versions = list_versions(test.id, tenant.id)
      assert length(versions) == 1

      version = hd(versions)
      assert version.version_action_type == :create
      assert version.version_action_name == :create
      assert version.user_id == user.id
      assert version.changes["name"] == "My Mock"
      assert version.changes["status_code"] == 200
    end
  end

  describe "update action" do
    test "creates a version record on test update with changed fields", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test} = create_test(tenant, user)

      {:ok, _updated} =
        test
        |> Ash.Changeset.for_update(
          :update,
          %{status_code: 404, name: "Updated Mock"},
          tenant: tenant.id,
          actor: user
        )
        |> Ash.update(tenant: tenant.id)

      versions = list_versions(test.id, tenant.id)
      assert length(versions) == 2

      [update_version | _] = versions
      assert update_version.version_action_type == :update
      assert update_version.version_action_name == :update
      assert update_version.changes["status_code"] == 404
      assert update_version.changes["name"] == "Updated Mock"
    end

    test "records the actor who made the change", %{tenant: tenant, user: user} do
      {:ok, test} = create_test(tenant, user)

      other_user = create_user(%{current_tenant_id: tenant.id})

      {:ok, _updated} =
        test
        |> Ash.Changeset.for_update(
          :update,
          %{status_code: 500},
          tenant: tenant.id,
          actor: other_user
        )
        |> Ash.update(tenant: tenant.id)

      versions = list_versions(test.id, tenant.id)
      [update_version | _] = versions
      assert update_version.user_id == other_user.id
    end
  end

  describe "destroy action" do
    test "creates a version record on test deletion", %{tenant: tenant, user: user} do
      {:ok, test} = create_test(tenant, user)
      test_id = test.id

      test
      |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant.id, actor: user)
      |> Ash.destroy!(tenant: tenant.id)

      versions = list_versions(test_id, tenant.id)
      destroy_version = Enum.find(versions, &(&1.version_action_type == :destroy))
      assert destroy_version != nil
      assert destroy_version.user_id == user.id
    end
  end

  describe "ignored attributes" do
    test "does not track ignored attributes in changes", %{tenant: tenant, user: user} do
      {:ok, test} = create_test(tenant, user)

      versions = list_versions(test.id, tenant.id)
      [create_version] = versions

      refute Map.has_key?(create_version.changes, "inserted_at")
      refute Map.has_key?(create_version.changes, "updated_at")
      refute Map.has_key?(create_version.changes, "last_staleness_check_at")
      refute Map.has_key?(create_version.changes, "last_executed_at")
      refute Map.has_key?(create_version.changes, "last_execution_status")
      refute Map.has_key?(create_version.changes, "update_available")
      refute Map.has_key?(create_version.changes, "source_exchange_snapshot")
    end
  end

  describe "action name tracking" do
    test "stores the action name on create", %{tenant: tenant, user: user} do
      {:ok, test} = create_test(tenant, user)

      versions = list_versions(test.id, tenant.id)
      [version] = versions
      assert version.version_action_name == :create
    end
  end

  # Helpers

  defp create_test(tenant, user, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      status_code: 200
    }

    TestResource
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end

  defp list_versions(source_id, tenant_id) do
    TestVersion
    |> Ash.Query.filter(version_source_id == ^source_id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.read!(authorize?: false, tenant: tenant_id)
  end
end
