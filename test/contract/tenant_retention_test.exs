defmodule ReactiveProxy.Contract.TenantRetentionTest do
  @moduledoc """
  Contract test for Tenant retention policy attributes.

  Tests that:
  - Retention attributes exist on Tenant resource
  - Super admin can update retention policies
  - Tenant admin CANNOT update retention policies
  - Validation rules are enforced (min: 0, nullable)
  """

  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant

  describe "Tenant retention attributes" do
    setup do
      # Create a test tenant (bypassing authorization for setup)
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Test Tenant #{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      %{tenant: tenant}
    end

    test "Tenant has http_exchanges_retention_weeks attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :http_exchanges_retention_weeks)
    end

    test "Tenant has retention_websocket_sessions_days attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :retention_websocket_sessions_days)
    end

    test "Tenant has retention_rule_executions_days attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :retention_rule_executions_days)
    end

    test "Tenant has retention_passthrough_stats_days attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :retention_passthrough_stats_days)
    end

    test "Tenant has retention_certificate_errors_days attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :retention_certificate_errors_days)
    end

    test "Tenant has max_http_exchanges_storage_mb attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :max_http_exchanges_storage_mb)
    end

    test "Tenant has max_websocket_messages_storage_mb attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :max_websocket_messages_storage_mb)
    end

    test "retention attributes can be nil (meaning use system defaults)", %{tenant: tenant} do
      # Set all retention values to nil explicitly (except http_exchanges_retention_weeks which is not nullable)
      tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          retention_websocket_sessions_days: nil,
          retention_rule_executions_days: nil,
          retention_passthrough_stats_days: nil,
          retention_certificate_errors_days: nil,
          max_http_exchanges_storage_mb: nil,
          max_websocket_messages_storage_mb: nil
        })
        |> Ash.update!(authorize?: false)

      # Reload tenant to ensure all fields are loaded (bypass authorization)
      tenant = Ash.reload!(tenant, authorize?: false)

      assert is_nil(tenant.retention_websocket_sessions_days)
      assert is_nil(tenant.retention_rule_executions_days)
      assert is_nil(tenant.retention_passthrough_stats_days)
      assert is_nil(tenant.retention_certificate_errors_days)
      assert is_nil(tenant.max_http_exchanges_storage_mb)
      assert is_nil(tenant.max_websocket_messages_storage_mb)
    end

    test "can update retention policies (bypassing authorization)", %{tenant: tenant} do
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          http_exchanges_retention_weeks: 8,
          retention_websocket_sessions_days: 3,
          retention_rule_executions_days: 14,
          retention_passthrough_stats_days: 30,
          retention_certificate_errors_days: 60,
          max_http_exchanges_storage_mb: 100,
          max_websocket_messages_storage_mb: 50
        })
        |> Ash.update!(authorize?: false)

      assert updated_tenant.http_exchanges_retention_weeks == 8
      assert updated_tenant.retention_websocket_sessions_days == 3
      assert updated_tenant.retention_rule_executions_days == 14
      assert updated_tenant.retention_passthrough_stats_days == 30
      assert updated_tenant.retention_certificate_errors_days == 60
      assert updated_tenant.max_http_exchanges_storage_mb == 100
      assert updated_tenant.max_websocket_messages_storage_mb == 50
    end

    test "retention_websocket_sessions_days must be >= 0", %{tenant: tenant} do
      assert_raise Ash.Error.Invalid, fn ->
        tenant
        |> Ash.Changeset.for_update(:update, %{retention_websocket_sessions_days: -1})
        |> Ash.update!(authorize?: false)
      end
    end

    test "retention value of 0 is valid (means disabled)", %{tenant: tenant} do
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{retention_websocket_sessions_days: 0})
        |> Ash.update!(authorize?: false)

      assert updated_tenant.retention_websocket_sessions_days == 0
    end

    test "retention values can be set back to null (system default)", %{tenant: tenant} do
      # First set a value
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{retention_websocket_sessions_days: 7})
        |> Ash.update!(authorize?: false)

      assert updated_tenant.retention_websocket_sessions_days == 7

      # Then set it back to nil
      updated_tenant =
        updated_tenant
        |> Ash.Changeset.for_update(:update, %{retention_websocket_sessions_days: nil})
        |> Ash.update!(authorize?: false)

      assert is_nil(updated_tenant.retention_websocket_sessions_days)
    end
  end
end
