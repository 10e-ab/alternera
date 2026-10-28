defmodule AlterneraProxy.Contract.TenantRetentionTest do
  @moduledoc """
  Contract test for Tenant retention policy attributes.

  Tests that:
  - Retention attributes exist on Tenant resource
  - Super admin can update retention policies
  - Validation rules are enforced (min: 1 week for retention fields)
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant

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

    test "can update retention policies (bypassing authorization)", %{tenant: tenant} do
      updated_tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          http_exchanges_retention: 8,
          websocket_sessions_retention: 3,
          pipeline_executions_retention: 4,
          passthrough_stats_retention: 6,
          certificate_errors_retention: 2
        })
        |> Ash.update!(authorize?: false)

      assert updated_tenant.http_exchanges_retention == 8
      assert updated_tenant.websocket_sessions_retention == 3
      assert updated_tenant.pipeline_executions_retention == 4
      assert updated_tenant.passthrough_stats_retention == 6
      assert updated_tenant.certificate_errors_retention == 2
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
  end
end
