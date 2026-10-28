defmodule AlterneraProxy.Integration.WebSocketSessionPartitionTest do
  @moduledoc """
  websocket_sessions rows created through the resource land in their tenant's week
  partition, a drop removes them, and a tenant-filtered query is pruned to
  that tenant's partitions. The Manager lifecycle itself is covered for every
  table type in `PartitionManagerTableTypesTest`.
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Proxy.WebSocketSession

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
  end

  describe "list_partitions returns session partitions" do
    test "partition list includes row count", %{tenant: tenant} do
      # Create some sessions
      {:ok, _} = create_session(tenant)
      {:ok, _} = create_session(tenant)

      # Force stats update
      AlterneraProxy.Repo.query("ANALYZE websocket_sessions")

      {:ok, partitions} = Manager.list_partitions(@table_type, tenant.id)

      # Should have at least one partition with row count
      assert Enum.any?(partitions, fn p -> is_integer(p.row_count) end)
    end
  end

  describe "query by tenant prunes partitions" do
    test "a tenant-filtered query scans that tenant's partitions and no other's", %{
      tenant: tenant,
      year: year,
      week: week
    } do
      {:ok, _session} = create_session(tenant)
      tenant2 = create_tenant(%{name: "WS Session Partition Test 2"})
      :ok = Manager.create_tenant_partition(@table_type, tenant2.id)
      :ok = Manager.create_week_partition(@table_type, tenant2.id, year, week)

      {:ok, %{rows: [[plan]]}} =
        AlterneraProxy.Repo.query(
          "EXPLAIN (FORMAT JSON) SELECT * FROM websocket_sessions WHERE tenant_id = $1",
          [Ecto.UUID.dump!(tenant.id)]
        )

      plan_text = inspect(plan)

      assert plan_text =~ Naming.tenant_partition_name(@table_type, tenant.id),
             "the plan does not scan the tenant's own partition: #{plan_text}"

      refute plan_text =~ Naming.tenant_partition_name(@table_type, tenant2.id),
             "the plan was not pruned — it scans another tenant's partition: #{plan_text}"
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

    case AlterneraProxy.Repo.query(query, [session_id_binary]) do
      {:ok, %{rows: [[partition]]}} -> partition
      _ -> nil
    end
  end
end
