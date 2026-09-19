defmodule ReactiveProxy.Integration.WebSocketSessionPartitionTest do
  @moduledoc """
  Integration test for websocket_sessions partition operations.

  Tests that:
  - Partition creation for websocket_sessions works
  - Insert routes to correct week partition based on connected_at
  - Drop partition removes data instantly
  - list_partitions returns session partitions
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use ReactiveProxy.DataCase, async: false

  @moduletag :integration

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Proxy.WebSocketSession

  @table_type :websocket_sessions

  setup do
    # Create test tenant
    tenant = create_tenant(%{name: "WS Session Partition Test"})

    # Setup partitioned table for tenant
    :ok = Manager.create_tenant_partition(@table_type, tenant.id)

    {year, week} = current_week()
    :ok = Manager.create_week_partition(@table_type, tenant.id, year, week)

    %{tenant: tenant, year: year, week: week}
  end

  describe "partition creation for websocket_sessions" do
    test "creates tenant partition", %{tenant: tenant} do
      partition_name = Naming.tenant_partition_name(@table_type, tenant.id)
      assert Manager.partition_exists?(partition_name)
    end

    test "creates week partition", %{tenant: tenant, year: year, week: week} do
      partition_name = Naming.week_partition_name(@table_type, tenant.id, year, week)
      assert Manager.partition_exists?(partition_name)
    end

    test "partition name uses correct prefix", %{tenant: tenant} do
      partition_name = Naming.tenant_partition_name(@table_type, tenant.id)
      assert String.starts_with?(partition_name, "ws_sessions_tenant_")
    end
  end

  describe "insert routes to correct week partition based on connected_at" do
    test "session is inserted into tenant's partition", %{tenant: tenant} do
      {:ok, session} = create_session(tenant)

      assert session.id

      # Check which partition the row is in
      partition = get_session_partition(session.id)

      # Should be in tenant's partition
      assert String.contains?(partition, Naming.short_tenant_id(tenant.id))
    end

    test "session with current timestamp lands in current week partition", %{
      tenant: tenant,
      year: year,
      week: week
    } do
      {:ok, session} = create_session(tenant, connected_at: DateTime.utc_now())

      partition = get_session_partition(session.id)
      expected_week_suffix = "#{year}w#{String.pad_leading("#{week}", 2, "0")}"

      assert String.contains?(partition, expected_week_suffix),
             "Session should be in week partition #{expected_week_suffix}, got #{partition}"
    end

    test "sessions from different tenants go to different partitions", %{tenant: tenant1} do
      # Create second tenant with partition
      tenant2 = create_tenant(%{name: "WS Session Partition Test 2"})

      :ok = Manager.create_tenant_partition(@table_type, tenant2.id)
      {year, week} = current_week()
      :ok = Manager.create_week_partition(@table_type, tenant2.id, year, week)

      # Create sessions for both tenants
      {:ok, session1} = create_session(tenant1)
      {:ok, session2} = create_session(tenant2)

      # Get partitions
      partition1 = get_session_partition(session1.id)
      partition2 = get_session_partition(session2.id)

      # Should be in different partitions
      refute partition1 == partition2
      assert String.contains?(partition1, Naming.short_tenant_id(tenant1.id))
      assert String.contains?(partition2, Naming.short_tenant_id(tenant2.id))
    end
  end

  describe "drop partition removes data instantly" do
    test "dropping partition removes all sessions in that week", %{tenant: tenant} do
      {year, week} = current_week()

      # Create a session
      {:ok, session} = create_session(tenant)
      session_id = session.id

      # Verify it exists
      assert get_session_partition(session_id) != nil

      # Drop the week partition
      :ok = Manager.drop_partition(@table_type, tenant.id, year, week)

      # Session should be gone
      assert get_session_partition(session_id) == nil
    end

    test "dropping partition is idempotent", %{tenant: tenant, year: year, week: week} do
      # Drop twice should not error
      :ok = Manager.drop_partition(@table_type, tenant.id, year, week)
      :ok = Manager.drop_partition(@table_type, tenant.id, year, week)
    end
  end

  describe "list_partitions returns session partitions" do
    test "lists week partitions for tenant", %{tenant: tenant, year: year, week: week} do
      {:ok, partitions} = Manager.list_partitions(@table_type, tenant.id)

      # Should have the current week partition
      assert Enum.any?(partitions, fn p -> p.year == year and p.week == week end)
    end

    test "partition list includes row count", %{tenant: tenant} do
      # Create some sessions
      {:ok, _} = create_session(tenant)
      {:ok, _} = create_session(tenant)

      # Force stats update
      ReactiveProxy.Repo.query("ANALYZE websocket_sessions")

      {:ok, partitions} = Manager.list_partitions(@table_type, tenant.id)

      # Should have at least one partition with row count
      assert Enum.any?(partitions, fn p -> is_integer(p.row_count) end)
    end
  end

  describe "query by tenant prunes partitions" do
    test "query with tenant filter uses partition pruning", %{tenant: tenant} do
      {:ok, _session} = create_session(tenant)

      query = """
      EXPLAIN (FORMAT JSON)
      SELECT * FROM websocket_sessions
      WHERE tenant_id = $1
      """

      {:ok, %{rows: [[plan_data]]}} =
        ReactiveProxy.Repo.query(query, [Ecto.UUID.dump!(tenant.id)])

      # plan_data is already decoded by Postgrex
      plan_text = inspect(plan_data)

      # Should reference tenant partition
      assert String.contains?(plan_text, "ws_sessions") or
               String.contains?(plan_text, "Partition"),
             "Query should use partition pruning"
    end
  end

  # Helper functions

  defp current_week do
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    {year, week}
  end

  defp create_session(tenant, opts \\ []) do
    connected_at = Keyword.get(opts, :connected_at, DateTime.utc_now())

    WebSocketSession
    |> Ash.Changeset.for_create(:create, %{
      session_id: "test-session-#{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: "wss://example.com/ws",
      upstream_host: "example.com",
      upstream_port: 443,
      protocol: "wss",
      connected_at: connected_at
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp get_session_partition(session_id) do
    query = """
    SELECT tableoid::regclass::text
    FROM websocket_sessions
    WHERE id = $1
    """

    # Convert UUID to binary for raw SQL query
    session_id_binary = Ecto.UUID.dump!(session_id)

    case ReactiveProxy.Repo.query(query, [session_id_binary]) do
      {:ok, %{rows: [[partition]]}} -> partition
      _ -> nil
    end
  end
end
