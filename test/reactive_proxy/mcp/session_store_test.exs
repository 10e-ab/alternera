defmodule ReactiveProxy.Mcp.SessionStoreTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Mcp.SessionStore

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
end
