defmodule Alternera.Mcp.SessionStoreTest do
  use ExUnit.Case, async: true

  alias Alternera.Mcp.SessionStore

  @owner "user-a"
  @other "user-b"

  setup do
    if :ets.whereis(:mcp_session_store) == :undefined do
      # Guard against a concurrent async test racing to init the same named table.
      try do
        SessionStore.init()
      rescue
        e in [ArgumentError] ->
          case :ets.whereis(:mcp_session_store) do
            :undefined -> reraise(e, __STACKTRACE__)
            _ -> :ok
          end
      end
    end

    :ok
  end

  describe "set_tenant/3 and get_tenant/2" do
    test "round-trip: set and get tenant for a session" do
      session_id = Ecto.UUID.generate()
      tenant_id = Ecto.UUID.generate()

      assert :ok = SessionStore.set_tenant(session_id, @owner, tenant_id)
      assert {:ok, ^tenant_id} = SessionStore.get_tenant(session_id, @owner)
    end

    test "set_tenant with nil session_id is a no-op" do
      assert :ok = SessionStore.set_tenant(nil, @owner, Ecto.UUID.generate())
    end

    test "overwrites existing entry for the same session" do
      session_id = Ecto.UUID.generate()
      tenant_id_1 = Ecto.UUID.generate()
      tenant_id_2 = Ecto.UUID.generate()

      SessionStore.set_tenant(session_id, @owner, tenant_id_1)
      SessionStore.set_tenant(session_id, @owner, tenant_id_2)

      assert {:ok, ^tenant_id_2} = SessionStore.get_tenant(session_id, @owner)
    end
  end

  describe "get_tenant/2" do
    test "returns {:error, :not_found} for unknown session" do
      session_id = Ecto.UUID.generate()
      assert {:error, :not_found} = SessionStore.get_tenant(session_id, @owner)
    end

    test "returns {:error, :not_found} for nil session_id" do
      assert {:error, :not_found} = SessionStore.get_tenant(nil, @owner)
    end
  end

  describe "delete/2" do
    test "removes an existing entry" do
      session_id = Ecto.UUID.generate()
      SessionStore.set_tenant(session_id, @owner, Ecto.UUID.generate())

      assert :ok = SessionStore.delete(session_id, @owner)
      assert {:error, :not_found} = SessionStore.get_tenant(session_id, @owner)
    end

    test "delete is a no-op for unknown session" do
      session_id = Ecto.UUID.generate()
      assert :ok = SessionStore.delete(session_id, @owner)
    end

    test "delete with nil session_id is a no-op" do
      assert :ok = SessionStore.delete(nil, @owner)
    end
  end

  describe "a session belongs to the user who wrote it" do
    test "another user reads nothing of it" do
      session_id = Ecto.UUID.generate()
      tenant_id = Ecto.UUID.generate()
      :ok = SessionStore.set_tenant(session_id, @owner, tenant_id)

      assert {:error, :not_found} = SessionStore.get_tenant(session_id, @other)
      assert {:ok, ^tenant_id} = SessionStore.get_tenant(session_id, @owner)
    end

    test "another user cannot move it to another tenant" do
      session_id = Ecto.UUID.generate()
      tenant_id = Ecto.UUID.generate()
      :ok = SessionStore.set_tenant(session_id, @owner, tenant_id)

      assert {:error, :not_owner} =
               SessionStore.set_tenant(session_id, @other, Ecto.UUID.generate())

      assert {:ok, ^tenant_id} = SessionStore.get_tenant(session_id, @owner)
    end

    test "another user cannot delete it" do
      session_id = Ecto.UUID.generate()
      tenant_id = Ecto.UUID.generate()
      :ok = SessionStore.set_tenant(session_id, @owner, tenant_id)

      assert :ok = SessionStore.delete(session_id, @other)
      assert {:ok, ^tenant_id} = SessionStore.get_tenant(session_id, @owner)
    end

    test "an expired session of another user may be taken over" do
      table = :ets.new(:mcp_session_store_owner_test, [:set, :public])
      expired = System.monotonic_time(:second) - SessionStore.ttl_seconds() - 1
      :ets.insert(table, {"old", @other, "tenant", expired})

      assert :ok = SessionStore.set_tenant(table, "old", @owner, "mine")
      assert {:ok, "mine"} = SessionStore.get_tenant(table, "old", @owner)
    end
  end

  describe "expiry and capacity" do
    # A private table per test: filling the named one to the cap would break
    # every other async test that goes through the MCP plug.
    setup do
      %{table: :ets.new(:mcp_session_store_test, [:set, :public])}
    end

    defp fill(table, count, inserted_at) do
      :ets.insert(table, for(i <- 1..count, do: {"filler-#{i}", @owner, "tenant", inserted_at}))
    end

    defp expired_at, do: System.monotonic_time(:second) - SessionStore.ttl_seconds() - 1

    test "an expired entry reads as not found and is dropped", %{table: table} do
      :ets.insert(table, {"old", @owner, "tenant", expired_at()})

      assert {:error, :not_found} = SessionStore.get_tenant(table, "old", @owner)
      assert :ets.lookup(table, "old") == []
    end

    test "sweep_expired/1 deletes expired entries only", %{table: table} do
      fill(table, 3, expired_at())
      :ok = SessionStore.set_tenant(table, "live", @owner, "tenant")

      assert SessionStore.sweep_expired(table) == 3
      assert :ets.info(table, :size) == 1
      assert {:ok, "tenant"} = SessionStore.get_tenant(table, "live", @owner)
    end

    test "a full table of live sessions refuses a new session", %{table: table} do
      fill(table, SessionStore.max_sessions(), System.monotonic_time(:second))

      assert {:error, :at_capacity} = SessionStore.set_tenant(table, "new", @owner, "tenant")
      assert {:error, :not_found} = SessionStore.get_tenant(table, "new", @owner)
    end

    test "a full table still refreshes an existing session", %{table: table} do
      fill(table, SessionStore.max_sessions(), System.monotonic_time(:second))

      assert :ok = SessionStore.set_tenant(table, "filler-1", @owner, "switched")
      assert {:ok, "switched"} = SessionStore.get_tenant(table, "filler-1", @owner)
    end

    test "a full table refreshes an existing session's activity timestamp", %{table: table} do
      fill(table, SessionStore.max_sessions(), expired_at())

      assert :ok = SessionStore.set_tenant(table, "filler-1", @owner, "tenant")
      assert {:ok, "tenant"} = SessionStore.get_tenant(table, "filler-1", @owner)
    end

    test "a full table sweeps expired sessions to admit a new one", %{table: table} do
      fill(table, SessionStore.max_sessions(), expired_at())

      assert :ok = SessionStore.set_tenant(table, "new", @owner, "tenant")
      assert {:ok, "tenant"} = SessionStore.get_tenant(table, "new", @owner)
      assert :ets.info(table, :size) == 1
    end
  end
end
