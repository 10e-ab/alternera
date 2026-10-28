defmodule AlterneraProxy.Contract.CleanupStatsTest do
  @moduledoc """
  Contract test for CleanupStats resource.

  Tests that:
  - CleanupStats resource exists in Monitoring domain
  - All required attributes exist
  - Validation rules are enforced
  - Can create cleanup stats records
  - Status values are constrained correctly
  """

  use AlterneraProxy.DataCase, async: true

  require Ash.Query
  import Ash.Expr

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Monitoring.CleanupStats

  describe "CleanupStats resource" do
    setup do
      # Create a test tenant
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Test Tenant #{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      %{tenant: tenant}
    end

    test "can create CleanupStats with all fields", %{tenant: tenant} do
      cleanup_stats =
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.utc_today(),
          http_exchanges_deleted: 100,
          websocket_sessions_deleted: 50,
          pipeline_executions_deleted: 200,
          passthrough_stats_deleted: 30,
          certificate_errors_deleted: 10,
          files_deleted: 75,
          storage_freed_mb: 123.45,
          duration_seconds: 28,
          status: :success
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert cleanup_stats.tenant_id == tenant.id
      assert cleanup_stats.cleanup_date == Date.utc_today()
      assert cleanup_stats.http_exchanges_deleted == 100
      assert cleanup_stats.websocket_sessions_deleted == 50
      assert cleanup_stats.pipeline_executions_deleted == 200
      assert cleanup_stats.passthrough_stats_deleted == 30
      assert cleanup_stats.certificate_errors_deleted == 10
      assert cleanup_stats.files_deleted == 75
      assert cleanup_stats.storage_freed_mb == 123.45
      assert cleanup_stats.duration_seconds == 28
      assert cleanup_stats.status == :success
    end

    test "can create CleanupStats with minimal fields (defaults apply)", %{tenant: tenant} do
      cleanup_stats =
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.utc_today(),
          status: :success
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert cleanup_stats.tenant_id == tenant.id
      assert cleanup_stats.cleanup_date == Date.utc_today()
      assert cleanup_stats.http_exchanges_deleted == 0
      assert cleanup_stats.websocket_sessions_deleted == 0
      assert cleanup_stats.pipeline_executions_deleted == 0
      assert cleanup_stats.passthrough_stats_deleted == 0
      assert cleanup_stats.certificate_errors_deleted == 0
      assert cleanup_stats.files_deleted == 0
      assert cleanup_stats.storage_freed_mb == 0.0
      assert cleanup_stats.status == :success
    end

    test "tenant_id must reference existing tenant" do
      fake_tenant_id = Ash.UUID.generate()

      assert_raise Ash.Error.Invalid, fn ->
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: fake_tenant_id,
          cleanup_date: Date.utc_today(),
          status: :success
        })
        |> Ash.create!(authorize?: false, tenant: fake_tenant_id)
      end
    end

    test "status must be one of allowed values", %{tenant: tenant} do
      # Valid status values
      for status <- [:success, :partial_failure, :failed] do
        cleanup_stats =
          CleanupStats
          |> Ash.Changeset.for_create(:create, %{
            tenant_id: tenant.id,
            cleanup_date: Date.utc_today(),
            status: status
          })
          |> Ash.create!(authorize?: false, tenant: tenant.id)

        assert cleanup_stats.status == status
      end

      # Invalid status value should fail
      assert_raise Ash.Error.Invalid, fn ->
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.utc_today(),
          status: :invalid_status
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end
    end

    test "count fields must be non-negative", %{tenant: tenant} do
      assert_raise Ash.Error.Invalid, fn ->
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.utc_today(),
          status: :success,
          http_exchanges_deleted: -1
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end
    end

    test "storage_freed_mb must be non-negative", %{tenant: tenant} do
      assert_raise Ash.Error.Invalid, fn ->
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.utc_today(),
          status: :success,
          storage_freed_mb: -10.5
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end
    end

    test "can record partial failure with error details", %{tenant: tenant} do
      error_details = %{
        "error_type" => "database_error",
        "message" => "Failed to delete websocket sessions",
        "failed_operations" => ["websocket_sessions"]
      }

      cleanup_stats =
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.utc_today(),
          status: :partial_failure,
          http_exchanges_deleted: 100,
          websocket_sessions_deleted: 0,
          error_details: error_details
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert cleanup_stats.status == :partial_failure
      assert cleanup_stats.error_details == error_details
    end

    test "can query cleanup stats by tenant_id", %{tenant: tenant} do
      # Create some cleanup stats
      for i <- 1..3 do
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.add(Date.utc_today(), -i),
          status: :success,
          http_exchanges_deleted: i * 10
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end

      # Query by tenant_id
      stats =
        CleanupStats
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id))
        |> Ash.Query.sort(cleanup_date: :desc)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert length(stats) == 3
      assert Enum.at(stats, 0).http_exchanges_deleted == 10
      assert Enum.at(stats, 1).http_exchanges_deleted == 20
      assert Enum.at(stats, 2).http_exchanges_deleted == 30
    end

    test "can query cleanup stats by date range", %{tenant: tenant} do
      today = Date.utc_today()
      yesterday = Date.add(today, -1)
      two_days_ago = Date.add(today, -2)

      # Create cleanup stats for different dates
      CleanupStats
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        cleanup_date: two_days_ago,
        status: :success
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      CleanupStats
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        cleanup_date: yesterday,
        status: :success
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      # Query by date range
      stats =
        CleanupStats
        |> Ash.Query.filter(
          expr(
            tenant_id == ^tenant.id and
              cleanup_date >= ^yesterday and
              cleanup_date <= ^today
          )
        )
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert length(stats) == 1
      assert Enum.at(stats, 0).cleanup_date == yesterday
    end

    test "CleanupStats has belongs_to relationship to Tenant", %{tenant: tenant} do
      cleanup_stats =
        CleanupStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          cleanup_date: Date.utc_today(),
          status: :success
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # Load the tenant relationship (Tenant resource has no multitenancy block,
      # so no `tenant:` option is needed here).
      loaded_stats =
        cleanup_stats
        |> Ash.load!(:tenant, authorize?: false)

      assert loaded_stats.tenant.id == tenant.id
      assert loaded_stats.tenant.name == tenant.name
    end
  end
end
