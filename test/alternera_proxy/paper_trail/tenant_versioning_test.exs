defmodule AlterneraProxy.PaperTrail.TenantVersioningTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers
  require Ash.Query

  alias AlterneraProxy.Accounts.Tenant.Version, as: TenantVersion

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    %{tenant: tenant, user: user}
  end

  describe "settings updates create versions" do
    test "recording settings update creates a version", %{tenant: tenant, user: user} do
      {:ok, _updated} =
        tenant
        |> Ash.Changeset.for_update(
          :update_recording,
          %{recording_mode: :record_selected},
          actor: user
        )
        |> Ash.update()

      versions = list_versions(tenant.id)
      update_versions = Enum.filter(versions, &(&1.version_action_type == :update))

      assert update_versions != []
      [version | _] = update_versions
      assert version.version_action_name == :update_recording
      assert version.changes["recording_mode"] == "record_selected"
    end

    test "rate limit settings update creates a version", %{tenant: tenant, user: user} do
      {:ok, _updated} =
        tenant
        |> Ash.Changeset.for_update(
          :update_rate_limits,
          %{rate_limit_enabled: true, rate_limit_http_per_second: 100},
          actor: user
        )
        |> Ash.update()

      versions = list_versions(tenant.id)
      update_versions = Enum.filter(versions, &(&1.version_action_type == :update))
      assert update_versions != []

      [version | _] = update_versions
      assert version.changes["rate_limit_enabled"] == true
      assert version.changes["rate_limit_http_per_second"] == 100
    end

    test "pool settings update creates a version", %{tenant: tenant, user: user} do
      {:ok, _updated} =
        tenant
        |> Ash.Changeset.for_update(
          :update_pool_settings,
          %{streaming_h1_pool_size: 20},
          actor: user
        )
        |> Ash.update()

      versions = list_versions(tenant.id)
      update_versions = Enum.filter(versions, &(&1.version_action_type == :update))
      assert update_versions != []

      [version | _] = update_versions
      assert version.changes["streaming_h1_pool_size"] == 20
    end
  end

  describe "actor tracking" do
    test "version records the user who made the change", %{tenant: tenant, user: user} do
      {:ok, _updated} =
        tenant
        |> Ash.Changeset.for_update(
          :update_recording,
          %{recording_mode: :record_selected},
          actor: user
        )
        |> Ash.update()

      versions = list_versions(tenant.id)
      update_versions = Enum.filter(versions, &(&1.version_action_type == :update))
      [version | _] = update_versions
      assert version.user_id == user.id
    end
  end

  describe "ignored attributes" do
    test "does not track timestamps in changes", %{tenant: tenant, user: user} do
      {:ok, _updated} =
        tenant
        |> Ash.Changeset.for_update(
          :update_recording,
          %{recording_mode: :record_selected},
          actor: user
        )
        |> Ash.update()

      versions = list_versions(tenant.id)

      for version <- versions do
        refute Map.has_key?(version.changes, "inserted_at")
        refute Map.has_key?(version.changes, "updated_at")
      end
    end
  end

  # Helpers

  defp list_versions(tenant_id) do
    TenantVersion
    |> Ash.Query.filter(version_source_id == ^tenant_id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.read!(authorize?: false)
  end
end
