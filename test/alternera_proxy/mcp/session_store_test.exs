defmodule AlterneraProxy.Mcp.SessionStoreTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Mcp.SessionStore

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

  describe "set_tenant/2 and get_tenant/1" do
    test "round-trip: set and get tenant for a session" do
      session_id = Ecto.UUID.generate()
      tenant_id = Ecto.UUID.generate()

      assert :ok = SessionStore.set_tenant(session_id, tenant_id)
      assert {:ok, ^tenant_id} = SessionStore.get_tenant(session_id)
    end

    test "set_tenant with nil session_id is a no-op" do
      assert :ok = SessionStore.set_tenant(nil, Ecto.UUID.generate())
    end

    test "overwrites existing entry for the same session" do
      session_id = Ecto.UUID.generate()
      tenant_id_1 = Ecto.UUID.generate()
      tenant_id_2 = Ecto.UUID.generate()

      SessionStore.set_tenant(session_id, tenant_id_1)
      SessionStore.set_tenant(session_id, tenant_id_2)

      assert {:ok, ^tenant_id_2} = SessionStore.get_tenant(session_id)
    end
  end

  describe "get_tenant/1" do
    test "returns {:error, :not_found} for unknown session" do
      session_id = Ecto.UUID.generate()
      assert {:error, :not_found} = SessionStore.get_tenant(session_id)
    end

    test "returns {:error, :not_found} for nil session_id" do
      assert {:error, :not_found} = SessionStore.get_tenant(nil)
    end
  end

  describe "delete/1" do
    test "removes an existing entry" do
      session_id = Ecto.UUID.generate()
      SessionStore.set_tenant(session_id, Ecto.UUID.generate())

      assert :ok = SessionStore.delete(session_id)
      assert {:error, :not_found} = SessionStore.get_tenant(session_id)
    end

    test "delete is a no-op for unknown session" do
      session_id = Ecto.UUID.generate()
      assert :ok = SessionStore.delete(session_id)
    end

    test "delete with nil session_id is a no-op" do
      assert :ok = SessionStore.delete(nil)
    end
  end

  describe "expiry and capacity" do
    # A private table per test: filling the named one to the cap would break
    # every other async test that goes through the MCP plug.
    setup do
      %{table: :ets.new(:mcp_session_store_test, [:set, :public])}
    end

    defp fill(table, count, inserted_at) do
      :ets.insert(table, for(i <- 1..count, do: {"filler-#{i}", "tenant", inserted_at}))
    end

    defp expired_at, do: System.monotonic_time(:second) - SessionStore.ttl_seconds() - 1

    test "an expired entry reads as not found and is dropped", %{table: table} do
      :ets.insert(table, {"old", "tenant", expired_at()})

      assert {:error, :not_found} = SessionStore.get_tenant(table, "old")
      assert :ets.lookup(table, "old") == []
    end

    test "sweep_expired/1 deletes expired entries only", %{table: table} do
      fill(table, 3, expired_at())
      :ok = SessionStore.set_tenant(table, "live", "tenant")

      assert SessionStore.sweep_expired(table) == 3
      assert :ets.info(table, :size) == 1
      assert {:ok, "tenant"} = SessionStore.get_tenant(table, "live")
    end

    test "a full table of live sessions refuses a new session", %{table: table} do
      fill(table, SessionStore.max_sessions(), System.monotonic_time(:second))

      assert {:error, :at_capacity} = SessionStore.set_tenant(table, "new", "tenant")
      assert {:error, :not_found} = SessionStore.get_tenant(table, "new")
    end

    test "a full table still refreshes an existing session", %{table: table} do
      fill(table, SessionStore.max_sessions(), System.monotonic_time(:second))

      assert :ok = SessionStore.set_tenant(table, "filler-1", "switched")
      assert {:ok, "switched"} = SessionStore.get_tenant(table, "filler-1")
    end

    test "a full table refreshes an existing session's activity timestamp", %{table: table} do
      fill(table, SessionStore.max_sessions(), expired_at())

      assert :ok = SessionStore.set_tenant(table, "filler-1", "tenant")
      assert {:ok, "tenant"} = SessionStore.get_tenant(table, "filler-1")
    end

    test "a full table sweeps expired sessions to admit a new one", %{table: table} do
      fill(table, SessionStore.max_sessions(), expired_at())

      assert :ok = SessionStore.set_tenant(table, "new", "tenant")
      assert {:ok, "tenant"} = SessionStore.get_tenant(table, "new")
      assert :ets.info(table, :size) == 1
    end
  end
end
