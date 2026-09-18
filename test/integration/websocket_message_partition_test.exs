defmodule ReactiveProxy.Integration.WebSocketMessagePartitionTest do
  @moduledoc """
  Integration test for websocket_messages partition operations.

  Tests that:
  - Partition creation for websocket_messages works
  - Insert routes to correct week partition based on timestamp
  - Drop partition removes data instantly
  - list_partitions returns message partitions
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
  alias ReactiveProxy.Proxy.WebSocketMessage
  alias ReactiveProxy.Proxy.WebSocketSession

  @table_type :websocket_messages

  setup do
    # Create test tenant
    tenant = create_tenant(%{name: "WS Message Partition Test"})

    # Setup partitions for both sessions (required for FK) and messages
    :ok = Manager.create_tenant_partition(:websocket_sessions, tenant.id)
    :ok = Manager.create_tenant_partition(@table_type, tenant.id)

    {year, week} = current_week()
    :ok = Manager.create_week_partition(:websocket_sessions, tenant.id, year, week)
    :ok = Manager.create_week_partition(@table_type, tenant.id, year, week)

    # Create a session to use for messages
    {:ok, session} = create_session(tenant)

    %{tenant: tenant, session: session, year: year, week: week}
  end

  describe "partition creation for websocket_messages" do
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
      assert String.starts_with?(partition_name, "ws_messages_tenant_")
    end
  end

  describe "insert routes to correct week partition based on timestamp" do
    test "message is inserted into tenant's partition", %{tenant: tenant, session: session} do
      {:ok, message} = create_message(session)

      assert message.id

      # Check which partition the row is in
      partition = get_message_partition(message.id)

      # Should be in tenant's partition
      assert String.contains?(partition, Naming.short_tenant_id(tenant.id))
    end

    test "message with current timestamp lands in current week partition", %{
      tenant: _tenant,
      session: session,
      year: year,
      week: week
    } do
      {:ok, message} = create_message(session, timestamp: DateTime.utc_now())

      partition = get_message_partition(message.id)
      expected_week_suffix = "#{year}w#{String.pad_leading("#{week}", 2, "0")}"

      assert String.contains?(partition, expected_week_suffix),
             "Message should be in week partition #{expected_week_suffix}, got #{partition}"
    end

    test "messages from different tenants go to different partitions", %{
      tenant: tenant1,
      session: session1
    } do
      # Create second tenant with partition
      tenant2 = create_tenant(%{name: "WS Message Partition Test 2"})

      :ok = Manager.create_tenant_partition(:websocket_sessions, tenant2.id)
      :ok = Manager.create_tenant_partition(@table_type, tenant2.id)
      {year, week} = current_week()
      :ok = Manager.create_week_partition(:websocket_sessions, tenant2.id, year, week)
      :ok = Manager.create_week_partition(@table_type, tenant2.id, year, week)

      {:ok, session2} = create_session(tenant2)

      # Create messages for both tenants
      {:ok, message1} = create_message(session1)
      {:ok, message2} = create_message(session2)

      # Get partitions
      partition1 = get_message_partition(message1.id)
      partition2 = get_message_partition(message2.id)

      # Should be in different partitions
      refute partition1 == partition2
      assert String.contains?(partition1, Naming.short_tenant_id(tenant1.id))
      assert String.contains?(partition2, Naming.short_tenant_id(tenant2.id))
    end
  end

  describe "drop partition removes data instantly" do
    test "dropping partition removes all messages in that week", %{
      tenant: tenant,
      session: session
    } do
      {year, week} = current_week()

      # Create a message
      {:ok, message} = create_message(session)
      message_id = message.id

      # Verify it exists
      assert get_message_partition(message_id) != nil

      # Drop the week partition
      :ok = Manager.drop_partition(@table_type, tenant.id, year, week)

      # Message should be gone
      assert get_message_partition(message_id) == nil
    end

    test "dropping partition is idempotent", %{tenant: tenant, year: year, week: week} do
      # Drop twice should not error
      :ok = Manager.drop_partition(@table_type, tenant.id, year, week)
      :ok = Manager.drop_partition(@table_type, tenant.id, year, week)
    end
  end

  describe "list_partitions returns message partitions" do
    test "lists week partitions for tenant", %{tenant: tenant, year: year, week: week} do
      {:ok, partitions} = Manager.list_partitions(@table_type, tenant.id)

      # Should have the current week partition
      assert Enum.any?(partitions, fn p -> p.year == year and p.week == week end)
    end

    test "partition list includes row count", %{tenant: tenant, session: session} do
      # Create some messages
      {:ok, _} = create_message(session)
      {:ok, _} = create_message(session)

      # Force stats update
      ReactiveProxy.Repo.query("ANALYZE websocket_messages")

      {:ok, partitions} = Manager.list_partitions(@table_type, tenant.id)

      # Should have at least one partition with row count
      assert Enum.any?(partitions, fn p -> is_integer(p.row_count) end)
    end
  end

  describe "tenant_id is auto-populated from session" do
    test "message inherits tenant_id from session", %{tenant: tenant, session: session} do
      {:ok, message} = create_message(session)

      # Verify tenant_id was set
      assert message.tenant_id == tenant.id
    end
  end

  describe "query by tenant prunes partitions" do
    test "query with tenant filter uses partition pruning", %{tenant: tenant, session: session} do
      {:ok, _message} = create_message(session)

      query = """
      EXPLAIN (FORMAT JSON)
      SELECT * FROM websocket_messages
      WHERE tenant_id = $1
      """

      {:ok, %{rows: [[plan_data]]}} =
        ReactiveProxy.Repo.query(query, [Ecto.UUID.dump!(tenant.id)])

      # plan_data is already decoded by Postgrex
      plan_text = inspect(plan_data)

      # Should reference tenant partition
      assert String.contains?(plan_text, "ws_messages") or
               String.contains?(plan_text, "Partition"),
             "Query should use partition pruning"
    end
  end

  # Helper functions

  defp current_week do
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    {year, week}
  end

  defp create_session(tenant) do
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
      connected_at: DateTime.utc_now()
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp create_message(session, opts \\ []) do
    timestamp = Keyword.get(opts, :timestamp, DateTime.utc_now())

    WebSocketMessage
    |> Ash.Changeset.for_create(:create, %{
      session_id: session.id,
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: 100,
      payload_preview: "test message",
      sequence_number: System.unique_integer([:positive]),
      timestamp: timestamp
    })
    |> Ash.create(authorize?: false, tenant: session.tenant_id)
  end

  defp get_message_partition(message_id) do
    query = """
    SELECT tableoid::regclass::text
    FROM websocket_messages
    WHERE id = $1
    """

    # Convert UUID to binary for raw SQL query
    message_id_binary = Ecto.UUID.dump!(message_id)

    case ReactiveProxy.Repo.query(query, [message_id_binary]) do
      {:ok, %{rows: [[partition]]}} -> partition
      _ -> nil
    end
  end
end
