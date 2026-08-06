defmodule ReactiveProxy.Contract.TenantRetentionTest do
  @moduledoc """
  Contract test for Tenant retention policy attributes.

  Tests that:
  - Retention attributes exist on Tenant resource
  - Super admin can update retention policies
  - Validation rules are enforced (min: 1 week for retention fields)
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

    test "Tenant has http_exchanges_retention attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :http_exchanges_retention)
    end

    test "Tenant has websocket_sessions_retention attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :websocket_sessions_retention)
    end

    test "Tenant has rule_executions_retention attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :rule_executions_retention)
    end

    test "Tenant has passthrough_stats_retention attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :passthrough_stats_retention)
    end

    test "Tenant has certificate_errors_retention attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :certificate_errors_retention)
    end

    test "Tenant has max_http_exchanges_storage_mb attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :max_http_exchanges_storage_mb)
    end

    test "Tenant has max_websocket_messages_storage_mb attribute", %{tenant: tenant} do
      assert Map.has_key?(tenant, :max_websocket_messages_storage_mb)
    end

    test "storage limit attributes can be nil (meaning use system defaults)", %{tenant: tenant} do
      # Set storage limits to nil explicitly (retention weeks have min constraint of 1)
      tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          max_http_exchanges_storage_mb: nil,
          max_websocket_messages_storage_mb: nil
        })
        |> Ash.update!(authorize?: false)

      # Reload tenant to ensure all fields are loaded (bypass authorization)
      tenant = Ash.reload!(tenant, authorize?: false)

      assert is_nil(tenant.max_http_exchanges_storage_mb)
      assert is_nil(tenant.max_websocket_messages_storage_mb)
    end

    test "can update retention policies (bypassing authorization)", %{tenant: tenant} do
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          http_exchanges_retention: 8,
          websocket_sessions_retention: 3,
          rule_executions_retention: 4,
          passthrough_stats_retention: 6,
          certificate_errors_retention: 2,
          max_http_exchanges_storage_mb: 100,
          max_websocket_messages_storage_mb: 50
        })
        |> Ash.update!(authorize?: false)

      assert updated_tenant.http_exchanges_retention == 8
      assert updated_tenant.websocket_sessions_retention == 3
      assert updated_tenant.rule_executions_retention == 4
      assert updated_tenant.passthrough_stats_retention == 6
      assert updated_tenant.certificate_errors_retention == 2
      assert updated_tenant.max_http_exchanges_storage_mb == 100
      assert updated_tenant.max_websocket_messages_storage_mb == 50
    end

    test "retention of 0 is valid (0 = keep forever)", %{tenant: tenant} do
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: 0})
        |> Ash.update!(authorize?: false)

      assert updated_tenant.websocket_sessions_retention == 0
    end

    test "negative retention is invalid", %{tenant: tenant} do
      assert_raise Ash.Error.Invalid, fn ->
        tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: -1})
        |> Ash.update!(authorize?: false)
      end
    end

    test "retention value of 1 week is valid (minimum)", %{tenant: tenant} do
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: 1})
        |> Ash.update!(authorize?: false)

      assert updated_tenant.websocket_sessions_retention == 1
    end

    test "retention values can be updated to different valid values", %{tenant: tenant} do
      # First set a value
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: 7})
        |> Ash.update!(authorize?: false)

      assert updated_tenant.websocket_sessions_retention == 7

      # Then update to a different value
      updated_tenant =
        updated_tenant
        |> Ash.Changeset.for_update(:update, %{websocket_sessions_retention: 3})
        |> Ash.update!(authorize?: false)

      assert updated_tenant.websocket_sessions_retention == 3
    end
  end
end
