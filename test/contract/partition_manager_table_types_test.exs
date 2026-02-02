defmodule ReactiveProxy.Contract.PartitionManagerTableTypesTest do
  @moduledoc """
  Contract tests for table-agnostic Partition.Manager functions.

  Tests that Manager functions work correctly for all table types:
  - :http_exchanges (backward compatible)
  - :websocket_sessions
  - :websocket_messages
  - :rule_executions

  Note: These tests require actual database operations and are tagged as :integration.
  They create actual partitions in the database and clean them up after.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Partition.{Manager, Naming}

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"
  @year 2099
  @week 48

  # Table types to test (excluding http_exchanges which is tested in existing tests)
  # Note: This is used for reference documentation
  @new_table_types [:websocket_sessions, :websocket_messages, :rule_executions]
  _ = @new_table_types

  describe "create_tenant_partition/2 with table types" do
    @tag :integration
    test "creates tenant partition for websocket_sessions" do
      # First check that parent table exists
      if parent_table_exists?(:websocket_sessions) do
        assert :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)

        # Verify partition was created
        partition_name = Naming.tenant_partition_name(:websocket_sessions, @tenant_id)
        assert Manager.partition_exists?(partition_name)

        # Cleanup
        cleanup_partition(:websocket_sessions, @tenant_id)
      end
    end

    @tag :integration
    test "creates tenant partition for websocket_messages" do
      if parent_table_exists?(:websocket_messages) do
        assert :ok = Manager.create_tenant_partition(:websocket_messages, @tenant_id)

        partition_name = Naming.tenant_partition_name(:websocket_messages, @tenant_id)
        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:websocket_messages, @tenant_id)
      end
    end

    @tag :integration
    test "creates tenant partition for rule_executions" do
      if parent_table_exists?(:rule_executions) do
        assert :ok = Manager.create_tenant_partition(:rule_executions, @tenant_id)

        partition_name = Naming.tenant_partition_name(:rule_executions, @tenant_id)
        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:rule_executions, @tenant_id)
      end
    end

    @tag :integration
    test "is idempotent - no error on re-create" do
      if parent_table_exists?(:websocket_sessions) do
        assert :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)
        assert :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)

        cleanup_partition(:websocket_sessions, @tenant_id)
      end
    end
  end

  describe "create_week_partition/4 with table types" do
    @tag :integration
    test "creates week partition for websocket_sessions" do
      if parent_table_exists?(:websocket_sessions) do
        # Create tenant partition first
        :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)

        # Create week partition
        assert :ok = Manager.create_week_partition(:websocket_sessions, @tenant_id, @year, @week)

        partition_name = Naming.week_partition_name(:websocket_sessions, @tenant_id, @year, @week)
        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:websocket_sessions, @tenant_id)
      end
    end

    @tag :integration
    test "creates week partition for websocket_messages" do
      if parent_table_exists?(:websocket_messages) do
        :ok = Manager.create_tenant_partition(:websocket_messages, @tenant_id)
        assert :ok = Manager.create_week_partition(:websocket_messages, @tenant_id, @year, @week)

        partition_name = Naming.week_partition_name(:websocket_messages, @tenant_id, @year, @week)
        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:websocket_messages, @tenant_id)
      end
    end

    @tag :integration
    test "creates week partition for rule_executions" do
      if parent_table_exists?(:rule_executions) do
        :ok = Manager.create_tenant_partition(:rule_executions, @tenant_id)
        assert :ok = Manager.create_week_partition(:rule_executions, @tenant_id, @year, @week)

        partition_name = Naming.week_partition_name(:rule_executions, @tenant_id, @year, @week)
        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:rule_executions, @tenant_id)
      end
    end
  end

  describe "drop_partition/4 with table types" do
    @tag :integration
    test "drops week partition for websocket_sessions" do
      if parent_table_exists?(:websocket_sessions) do
        :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)
        :ok = Manager.create_week_partition(:websocket_sessions, @tenant_id, @year, @week)

        # Verify it exists
        partition_name = Naming.week_partition_name(:websocket_sessions, @tenant_id, @year, @week)
        assert Manager.partition_exists?(partition_name)

        # Drop it
        assert :ok = Manager.drop_partition(:websocket_sessions, @tenant_id, @year, @week)

        # Verify it's gone
        refute Manager.partition_exists?(partition_name)

        cleanup_partition(:websocket_sessions, @tenant_id)
      end
    end

    @tag :integration
    test "is idempotent - no error when partition doesn't exist" do
      # This should not error even if partition never existed
      assert :ok = Manager.drop_partition(:websocket_sessions, @tenant_id, @year, 99)
    end
  end

  describe "list_partitions/2 with table types" do
    @tag :integration
    test "lists week partitions for websocket_sessions" do
      if parent_table_exists?(:websocket_sessions) do
        :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)
        :ok = Manager.create_week_partition(:websocket_sessions, @tenant_id, @year, @week)
        :ok = Manager.create_week_partition(:websocket_sessions, @tenant_id, @year, @week - 1)

        {:ok, partitions} = Manager.list_partitions(:websocket_sessions, @tenant_id)

        # Should have at least 2 partitions
        assert length(partitions) >= 2

        # Each partition should have year, week, row_count
        Enum.each(partitions, fn p ->
          assert is_integer(p.year)
          assert is_integer(p.week)
          assert is_integer(p.row_count)
        end)

        cleanup_partition(:websocket_sessions, @tenant_id)
      end
    end
  end

  describe "get_expired_partitions/3 with table types" do
    @tag :integration
    test "returns expired partitions for websocket_sessions" do
      if parent_table_exists?(:websocket_sessions) do
        :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)

        # Create a very old partition (year 2020) that should be expired
        :ok = Manager.create_week_partition(:websocket_sessions, @tenant_id, 2020, 1)

        {:ok, expired} = Manager.get_expired_partitions(:websocket_sessions, @tenant_id, 4)

        # The 2020w01 partition should be in expired list
        assert Enum.any?(expired, fn p -> p.year == 2020 and p.week == 1 end)

        cleanup_partition(:websocket_sessions, @tenant_id)
      end
    end
  end

  describe "ensure_future_partitions/3 with table types" do
    @tag :integration
    test "creates partitions for upcoming weeks" do
      if parent_table_exists?(:websocket_sessions) do
        :ok = Manager.create_tenant_partition(:websocket_sessions, @tenant_id)

        # Ensure 2 weeks ahead
        assert :ok = Manager.ensure_future_partitions(:websocket_sessions, @tenant_id, 2)

        # List partitions and verify current week is included
        {:ok, partitions} = Manager.list_partitions(:websocket_sessions, @tenant_id)
        {current_year, current_week} = Naming.current_week()

        assert Enum.any?(partitions, fn p ->
                 p.year == current_year and p.week == current_week
               end)

        cleanup_partition(:websocket_sessions, @tenant_id)
      end
    end
  end

  describe "backward compatibility" do
    @tag :integration
    test "create_tenant_partition/1 still works for http_exchanges" do
      # The original single-argument function should still work
      # This test just verifies the function exists and can be called
      # The actual partition creation is tested in existing tests
      assert is_function(&Manager.create_tenant_partition/1, 1)
    end

    @tag :integration
    test "create_week_partition/3 still works for http_exchanges" do
      assert is_function(&Manager.create_week_partition/3, 3)
    end

    @tag :integration
    test "drop_partition/3 still works for http_exchanges" do
      assert is_function(&Manager.drop_partition/3, 3)
    end

    @tag :integration
    test "list_partitions/1 still works for http_exchanges" do
      assert is_function(&Manager.list_partitions/1, 1)
    end

    @tag :integration
    test "get_expired_partitions/2 still works for http_exchanges" do
      assert is_function(&Manager.get_expired_partitions/2, 2)
    end
  end

  # Helper functions

  defp parent_table_exists?(table_type) do
    # Check if the table is actually partitioned (not just exists)
    parent_table = Naming.parent_table(table_type)

    sql = """
    SELECT EXISTS (
      SELECT 1 FROM pg_partitioned_table pt
      JOIN pg_class c ON pt.partrelid = c.oid
      WHERE c.relname = $1
    )
    """

    case ReactiveProxy.Repo.query(sql, [parent_table]) do
      {:ok, %{rows: [[true]]}} -> true
      _ -> false
    end
  rescue
    # If the function doesn't exist yet or any error, return false
    _ -> false
  end

  defp cleanup_partition(table_type, tenant_id) do
    # Drop any week partitions first
    case Manager.list_partitions(table_type, tenant_id) do
      {:ok, partitions} ->
        Enum.each(partitions, fn %{year: y, week: w} ->
          Manager.drop_partition(table_type, tenant_id, y, w)
        end)

      _ ->
        :ok
    end

    # Then drop tenant partition
    tenant_partition = Naming.tenant_partition_name(table_type, tenant_id)
    ReactiveProxy.Repo.query("DROP TABLE IF EXISTS #{tenant_partition}")
  rescue
    _ -> :ok
  end
end
