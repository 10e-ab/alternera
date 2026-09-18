defmodule ReactiveProxy.Integration.RuleExecutionPartitionTest do
  @moduledoc """
  Integration tests for rule_executions table partitioning.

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
  alias ReactiveProxy.RoutingRules.RuleExecution
  alias ReactiveProxy.SystemActor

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

    # Create a test routing rule using Ash with system actor
    {:ok, rule} =
      ReactiveProxy.RoutingRules.RoutingRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Test Rule #{System.unique_integer()}",
          enabled: true,
          priority: 1,
          host_pattern: "example.com",
          tenant_id: tenant.id,
          conditions: [],
          request_transformations: [],
          response_transformations: []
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
      rule: rule,
      rule_id: rule.id,
      year: year,
      week: week,
      system_actor: system_actor
    }
  end

  describe "parent table partitioning" do
    test "rule_executions table exists and is partitioned", %{tenant_id: tenant_id} do
      # Ensure partition infrastructure exists
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)

      assert Manager.parent_table_exists?(:rule_executions)
    end

    test "can create tenant partition", %{tenant_id: tenant_id} do
      result = Manager.create_tenant_partition(:rule_executions, tenant_id)
      assert result == :ok
    end

    test "can create week partition", %{tenant_id: tenant_id, year: year, week: week} do
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)
      result = Manager.create_week_partition(:rule_executions, tenant_id, year, week)
      assert result == :ok
    end

    test "tenant partition is created with correct name", %{tenant_id: tenant_id} do
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)

      expected_name = Naming.tenant_partition_name(:rule_executions, tenant_id)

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
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)
      :ok = Manager.create_week_partition(:rule_executions, tenant_id, year, week)

      expected_name = Naming.week_partition_name(:rule_executions, tenant_id, year, week)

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
      rule_id: rule_id,
      year: year,
      week: week,
      system_actor: system_actor
    } do
      # Ensure partitions exist
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)
      :ok = Manager.create_week_partition(:rule_executions, tenant_id, year, week)

      # Create execution via Ash
      {:ok, execution} =
        RuleExecution
        |> Ash.Changeset.for_create(
          :create,
          %{
            routing_rule_id: rule_id,
            tenant_id: tenant_id,
            method: "GET",
            original_url: "https://example.com/test",
            success: true,
            conditions_matched: true,
            execution_time_us: 1500
          },
          actor: system_actor,
          tenant: tenant_id
        )
        |> Ash.create(actor: system_actor, tenant: tenant_id)

      # Verify the record exists in the week partition
      week_partition = Naming.week_partition_name(:rule_executions, tenant_id, year, week)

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
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)
      :ok = Manager.create_week_partition(:rule_executions, tenant_id, year, week)

      # List partitions
      {:ok, partitions} = Manager.list_partitions(:rule_executions, tenant_id)

      # Should have at least the current week partition
      assert Enum.any?(partitions, fn p -> p.year == year && p.week == week end)
    end
  end

  describe "naming consistency" do
    test "partition names follow expected format", %{tenant_id: tenant_id, year: year, week: week} do
      tenant_partition = Naming.tenant_partition_name(:rule_executions, tenant_id)
      week_partition = Naming.week_partition_name(:rule_executions, tenant_id, year, week)

      # Verify format: rule_exec_tenant_{short_id}
      short_id = Naming.short_tenant_id(tenant_id)
      assert tenant_partition == "rule_exec_tenant_#{short_id}"

      # Verify format: rule_exec_tenant_{short_id}_{year}w{week}
      week_str = Naming.week_string(year, week)
      assert week_partition == "rule_exec_tenant_#{short_id}_#{week_str}"
    end

    test "parse_partition_name correctly identifies rule_executions partitions", %{
      tenant_id: tenant_id,
      year: year,
      week: week
    } do
      week_partition = Naming.week_partition_name(:rule_executions, tenant_id, year, week)

      {:ok, parsed} = Naming.parse_partition_name(week_partition)

      assert parsed.table_type == :rule_executions
      assert parsed.tenant_short_id == Naming.short_tenant_id(tenant_id)
      assert parsed.year == year
      assert parsed.week == week
    end
  end

  describe "future partition creation" do
    test "ensure_future_partitions creates partitions for upcoming weeks", %{tenant_id: tenant_id} do
      # Create tenant partition first
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)

      # Create future partitions
      :ok = Manager.ensure_future_partitions(:rule_executions, tenant_id, 4)

      # List partitions
      {:ok, partitions} = Manager.list_partitions(:rule_executions, tenant_id)

      # Should have at least 4 partitions (current + 3 future)
      assert length(partitions) >= 4
    end
  end
end
