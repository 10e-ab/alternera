defmodule ReactiveProxy.Contract.WebSocketMessageTenantIdTest do
  @moduledoc """
  Contract tests for WebSocket message tenant_id denormalization.

  Tests that WebSocketMessage has a tenant_id attribute that is:
  - Automatically populated from the session on create
  - Required for partitioning purposes
  - Consistent with the session's tenant_id
  """
  use ReactiveProxy.DataCase, async: true

  require Ash.Query
  import Ash.Expr
  import ReactiveProxy.TestHelpers

  alias Ash.Resource.Info, as: ResourceInfo
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxy.Proxy.WebSocketMessage
  alias ReactiveProxy.Proxy.WebSocketSession

  @valid_session_attrs %{
    session_id: "test-session-id-123",
    client_ip: "127.0.0.1",
    client_port: 12_345,
    upstream_url: "wss://example.com/ws",
    upstream_host: "example.com",
    upstream_port: 443,
    protocol: "wss"
  }

  @valid_message_attrs %{
    direction: "client_to_server",
    message_type: "text",
    opcode: 1,
    payload_size: 100,
    payload_preview: "Hello, World!",
    sequence_number: 1
  }

  describe "WebSocketMessage tenant_id attribute" do
    test "schema has tenant_id attribute" do
      # Verify the attribute exists in the schema
      attributes = ResourceInfo.attributes(WebSocketMessage)
      attribute_names = Enum.map(attributes, & &1.name)

      assert :tenant_id in attribute_names
    end

    test "tenant_id is a uuid type" do
      attributes = ResourceInfo.attributes(WebSocketMessage)
      tenant_id_attr = Enum.find(attributes, &(&1.name == :tenant_id))

      assert tenant_id_attr != nil
      assert tenant_id_attr.type == Ash.Type.UUID
    end
  end

  describe "WebSocketMessage create with tenant_id" do
    setup do
      # Create a test tenant using the helper
      tenant = create_tenant()

      # Create a session for that tenant with proper tenant context
      {:ok, session} =
        WebSocketSession
        |> Ash.Changeset.for_create(:create, Map.put(@valid_session_attrs, :tenant_id, tenant.id))
        |> Ash.create(authorize?: false, tenant: tenant.id)

      %{tenant: tenant, session: session}
    end

    test "auto-populates tenant_id from session on create", %{tenant: tenant, session: session} do
      {:ok, message} =
        WebSocketMessage
        |> Ash.Changeset.for_create(
          :create,
          Map.put(@valid_message_attrs, :session_id, session.id)
        )
        |> Ash.create(authorize?: false, tenant: tenant.id)

      assert message.tenant_id == tenant.id
    end

    test "tenant_id matches session's tenant_id", %{tenant: tenant, session: session} do
      # Use base :create action which accepts all fields
      {:ok, message} =
        WebSocketMessage
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(@valid_message_attrs, %{session_id: session.id})
        )
        |> Ash.create(authorize?: false, tenant: tenant.id)

      assert message.tenant_id == tenant.id
      assert message.tenant_id == session.tenant_id
    end

    test "tenant_id is set for multiple messages", %{session: session} do
      # Create multiple messages to verify tenant_id is consistently set
      for seq <- 1..3 do
        attrs =
          @valid_message_attrs
          |> Map.put(:session_id, session.id)
          |> Map.put(:sequence_number, seq)

        {:ok, message} =
          WebSocketMessage
          |> Ash.Changeset.for_create(:create, attrs)
          |> Ash.create(authorize?: false, tenant: session.tenant_id)

        assert message.tenant_id == session.tenant_id,
               "tenant_id not set for message #{seq}"
      end
    end
  end

  describe "WebSocketMessage query by tenant_id" do
    setup do
      # Create two tenants using the helper
      tenant1 = create_tenant()
      tenant2 = create_tenant()

      # Create sessions for each tenant with proper tenant context
      {:ok, session1} =
        WebSocketSession
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(@valid_session_attrs, %{
            session_id: "session-tenant-1",
            tenant_id: tenant1.id
          })
        )
        |> Ash.create(authorize?: false, tenant: tenant1.id)

      {:ok, session2} =
        WebSocketSession
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(@valid_session_attrs, %{
            session_id: "session-tenant-2",
            tenant_id: tenant2.id
          })
        )
        |> Ash.create(authorize?: false, tenant: tenant2.id)

      # Create messages for each session
      {:ok, msg1} =
        WebSocketMessage
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(@valid_message_attrs, %{session_id: session1.id, sequence_number: 1})
        )
        |> Ash.create(authorize?: false, tenant: tenant1.id)

      {:ok, msg2} =
        WebSocketMessage
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(@valid_message_attrs, %{session_id: session2.id, sequence_number: 1})
        )
        |> Ash.create(authorize?: false, tenant: tenant2.id)

      %{
        tenant1: tenant1,
        tenant2: tenant2,
        session1: session1,
        session2: session2,
        msg1: msg1,
        msg2: msg2
      }
    end

    test "messages have correct tenant_id", %{
      tenant1: tenant1,
      tenant2: tenant2,
      msg1: msg1,
      msg2: msg2
    } do
      assert msg1.tenant_id == tenant1.id
      assert msg2.tenant_id == tenant2.id
    end

    test "can filter messages by tenant_id", %{tenant1: tenant1, msg1: msg1, msg2: msg2} do
      tenant1_id = tenant1.id

      {:ok, messages} =
        WebSocketMessage
        |> TrafficQuery.all_history("test assertion: every message seeded for this tenant")
        |> Ash.Query.filter(expr(tenant_id == ^tenant1_id))
        |> Ash.read(authorize?: false, tenant: tenant1.id)

      message_ids = Enum.map(messages, & &1.id)

      assert messages != []
      assert Enum.all?(messages, &(&1.tenant_id == tenant1.id))
      assert msg1.id in message_ids
      # Cross-tenant isolation: tenant2's message must not appear under tenant1.
      refute msg2.id in message_ids
    end
  end
end
