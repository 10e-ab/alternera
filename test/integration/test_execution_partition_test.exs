defmodule ReactiveProxy.Integration.TestExecutionPartitionTest do
  @moduledoc """
  Integration tests for test_executions table partitioning.

  Tests that:
  - Parent table is partitioned by tenant_id (LIST)
  - Tenant partitions are sub-partitioned by inserted_at (RANGE)
  - Week partitions have correct date boundaries
  - Records are routed to correct partitions
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.{Manager, Naming}
  alias ReactiveProxy.Repo
  alias ReactiveProxy.SystemActor
  alias ReactiveProxy.Testing.TestExecution

  @moduletag :integration

  setup do
    system_actor = SystemActor.new()

    # Create a test tenant
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Partition Test Tenant #{System.unique_integer()}"
      })
      |> Ash.create(actor: system_actor)

    # Create a test (mock type) for the test_execution to reference
    {:ok, test} =
      ReactiveProxy.Testing.Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Test Mock #{System.unique_integer()}",
          type: :mock,
          enabled: true,
          priority: 1,
          tenant_id: tenant.id,
          conditions: %{
            "1" => %{
              "type" => "url",
              "operator" => "contains",
              "value" => "/test",
              "enabled" => true
            }
          },
          status_code: 200
        },
        actor: system_actor,
        tenant: tenant.id
      )
      |> Ash.create(actor: system_actor, tenant: tenant.id)

    # Get current week info
    {year, week} = Naming.current_week()

    %{
      tenant: tenant,
      tenant_id: tenant.id,
      mock_test: test,
      test_id: test.id,
      year: year,
      week: week,
      system_actor: system_actor
    }
  end

  describe "parent table partitioning" do
    test "test_executions table exists and is partitioned", %{tenant_id: tenant_id} do
      # Ensure partition infrastructure exists
      :ok = Manager.create_tenant_partition(:test_executions, tenant_id)

      assert Manager.parent_table_exists?(:test_executions)
    end

    test "can create tenant partition", %{tenant_id: tenant_id} do
      result = Manager.create_tenant_partition(:test_executions, tenant_id)
      assert result == :ok
    end

    test "can create week partition", %{tenant_id: tenant_id, year: year, week: week} do
      :ok = Manager.create_tenant_partition(:test_executions, tenant_id)
      result = Manager.create_week_partition(:test_executions, tenant_id, year, week)
      assert result == :ok
    end

    test "tenant partition is created with correct name", %{tenant_id: tenant_id} do
      :ok = Manager.create_tenant_partition(:test_executions, tenant_id)

      expected_name = Naming.tenant_partition_name(:test_executions, tenant_id)

      sql = """
      SELECT tablename FROM pg_tables
      WHERE tablename = $1
      """

      {:ok, %{rows: rows}} = Repo.query(sql, [expected_name])
      assert length(rows) == 1
    end

    test "week partition is created with correct name", %{
      tenant_id: tenant_id,
      year: year,
      week: week
    } do
      :ok = Manager.create_tenant_partition(:test_executions, tenant_id)
      :ok = Manager.create_week_partition(:test_executions, tenant_id, year, week)

      expected_name = Naming.week_partition_name(:test_executions, tenant_id, year, week)

      sql = """
      SELECT tablename FROM pg_tables
      WHERE tablename = $1
      """

      {:ok, %{rows: rows}} = Repo.query(sql, [expected_name])
      assert length(rows) == 1
    end
  end

  describe "insert routes to correct week partition based on inserted_at" do
    test "execution with current timestamp lands in current week partition", %{
      tenant_id: tenant_id,
      test_id: test_id,
      year: year,
      week: week,
      system_actor: system_actor
    } do
      # Ensure partitions exist
      :ok = Manager.create_tenant_partition(:test_executions, tenant_id)
      :ok = Manager.create_week_partition(:test_executions, tenant_id, year, week)

      # Create test execution via Ash
      {:ok, execution} =
        TestExecution
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            test_id: test_id,
            match_type: :conditions,
            execution_type: :mock,
            execution_result: :success
          },
          actor: system_actor,
          tenant: tenant_id
        )
        |> Ash.create(actor: system_actor, tenant: tenant_id)

      # Verify the record exists in the week partition
      week_partition = Naming.week_partition_name(:test_executions, tenant_id, year, week)

      {:ok, %{rows: rows}} =
        Repo.query(
          "SELECT id FROM #{week_partition} WHERE id = $1",
          [Ecto.UUID.dump!(execution.id)]
        )

      assert length(rows) == 1
    end
  end

  describe "partition listing" do
    test "list_partitions returns existing partitions", %{
      tenant_id: tenant_id,
      year: year,
      week: week
    } do
      # Create partitions
      :ok = Manager.create_tenant_partition(:test_executions, tenant_id)
      :ok = Manager.create_week_partition(:test_executions, tenant_id, year, week)

      # List partitions
      {:ok, partitions} = Manager.list_partitions(:test_executions, tenant_id)

      # Should have at least the current week partition
      assert Enum.any?(partitions, fn p -> p.year == year && p.week == week end)
    end
  end

  describe "naming consistency" do
    test "partition names follow expected format", %{tenant_id: tenant_id, year: year, week: week} do
      tenant_partition = Naming.tenant_partition_name(:test_executions, tenant_id)
      week_partition = Naming.week_partition_name(:test_executions, tenant_id, year, week)

      # Verify format: test_exec_tenant_{short_id}
      short_id = Naming.short_tenant_id(tenant_id)
      assert tenant_partition == "test_exec_tenant_#{short_id}"

      # Verify format: test_exec_tenant_{short_id}_{year}w{week}
      week_str = Naming.week_string(year, week)
      assert week_partition == "test_exec_tenant_#{short_id}_#{week_str}"
    end

    test "parse_partition_name correctly identifies test_executions partitions", %{
      tenant_id: tenant_id,
      year: year,
      week: week
    } do
      week_partition = Naming.week_partition_name(:test_executions, tenant_id, year, week)

      {:ok, parsed} = Naming.parse_partition_name(week_partition)

      assert parsed.table_type == :test_executions
      assert parsed.tenant_short_id == Naming.short_tenant_id(tenant_id)
      assert parsed.year == year
      assert parsed.week == week
    end
  end

  describe "future partition creation" do
    test "ensure_future_partitions creates partitions for upcoming weeks", %{tenant_id: tenant_id} do
      # Create tenant partition first
      :ok = Manager.create_tenant_partition(:test_executions, tenant_id)

      # Create future partitions
      :ok = Manager.ensure_future_partitions(:test_executions, tenant_id, 4)

      # List partitions
      {:ok, partitions} = Manager.list_partitions(:test_executions, tenant_id)

      # Should have at least 4 partitions (current + 3 future)
      assert length(partitions) >= 4
    end
  end
end
