defmodule AlterneraWeb.Plugs.McpSessionTenantTest do
  @moduledoc """
  A disabled tenant is not a usable MCP context: whatever source resolves it
  (pinned key, session, default, membership fallback), the request proceeds
  with NO tenant set, and a user parked on a disabled tenant is re-homed to
  an enabled membership — mirroring `LiveUserAuth`'s web-side gate.
  """
  use Alternera.DataCase, async: true

  import Plug.Test

  alias Alternera.TestHelpers
  alias AlterneraWeb.Plugs.McpSessionTenant

  defp call_plug(actor) do
    conn(:post, "/mcp")
    |> Ash.PlugHelpers.set_actor(actor)
    |> McpSessionTenant.call(McpSessionTenant.init([]))
  end

  defp disable!(tenant) do
    Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)
  end

  test "an enabled current tenant resolves as the MCP context" do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    conn = call_plug(user)
    assert Ash.PlugHelpers.get_tenant(conn) == tenant.id
  end

  test "a disabled current tenant with no other membership yields no context" do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    disable!(tenant)

    conn = call_plug(user)
    assert Ash.PlugHelpers.get_tenant(conn) == nil
  end

  test "a user parked on a disabled tenant is re-homed to an enabled membership" do
    disabled = TestHelpers.create_tenant()
    enabled = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: disabled.id})
    TestHelpers.create_membership(user, enabled)
    disable!(disabled)

    conn = call_plug(user)
    assert Ash.PlugHelpers.get_tenant(conn) == enabled.id
  end

  test "the membership fallback skips disabled tenants" do
    disabled = TestHelpers.create_tenant()
    enabled = TestHelpers.create_tenant()
    # No current_tenant_id at all — resolution rides memberships alone.
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, disabled)
    TestHelpers.create_membership(user, enabled)
    disable!(disabled)

    conn = call_plug(user)
    assert Ash.PlugHelpers.get_tenant(conn) == enabled.id
  end

  describe "session store writes" do
    alias Alternera.Accounts.ApiKey
    alias Alternera.Mcp.SessionStore

    defp with_key(user, attrs) do
      api_key =
        ApiKey
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(
            %{
              user_id: user.id,
              name: "test key #{System.unique_integer([:positive])}",
              expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
            },
            attrs
          ),
          authorize?: false
        )
        |> Ash.create!()

      %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, api_key)}
    end

    defp call_plug(actor, session_id) do
      conn(:post, "/mcp")
      |> Plug.Conn.put_req_header("mcp-session-id", session_id)
      |> Ash.PlugHelpers.set_actor(actor)
      |> McpSessionTenant.call(McpSessionTenant.init([]))
    end

    # Only an unpinned super-admin key ever reads its session's tenant back,
    # so no other key may spend one of the store's capped slots.
    test "a tenant-pinned key writes no session entry" do
      tenant = TestHelpers.create_tenant()
      user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
      actor = with_key(user, %{tenant_id: tenant.id, role: :tenant_admin})
      session_id = Ecto.UUID.generate()

      conn = call_plug(actor, session_id)

      assert Ash.PlugHelpers.get_tenant(conn) == tenant.id
      assert {:error, :not_found} = SessionStore.get_tenant(session_id, user.id)
    end

    # Going on with no tenant would leave the tools that need none, some of
    # which reach every tenant the user is in.
    test "a pinned key whose user lost the tenant is refused" do
      tenant = TestHelpers.create_tenant()
      user = TestHelpers.create_user()
      membership = TestHelpers.create_membership(user, tenant)
      actor = with_key(user, %{tenant_id: tenant.id, role: :tenant_admin})
      refute call_plug(actor).halted

      Ash.destroy!(membership, authorize?: false)
      conn = call_plug(actor)
      assert conn.halted
      assert conn.status == 403
      assert %{"error" => %{"message" => message}} = Jason.decode!(conn.resp_body)
      assert message =~ "tenant"
    end

    test "a pinned key of a disabled tenant is refused" do
      tenant = TestHelpers.create_tenant()
      user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
      actor = with_key(user, %{tenant_id: tenant.id, role: :tenant_admin})
      disable!(tenant)

      conn = call_plug(actor)
      assert conn.halted
      assert conn.status == 403
    end

    test "an unpinned key with no tenant goes on without one" do
      user = TestHelpers.create_user(%{is_super_admin: true})
      conn = call_plug(with_key(user, %{role: :super_admin}))
      refute conn.halted
      assert Ash.PlugHelpers.get_tenant(conn) == nil
    end

    test "an unpinned super-admin key records its session's tenant" do
      tenant = TestHelpers.create_tenant()
      user = TestHelpers.create_user(%{is_super_admin: true, current_tenant_id: tenant.id})
      actor = with_key(user, %{role: :super_admin})
      session_id = Ecto.UUID.generate()

      conn = call_plug(actor, session_id)

      assert Ash.PlugHelpers.get_tenant(conn) == tenant.id
      assert {:ok, tenant_id} = SessionStore.get_tenant(session_id, user.id)
      assert tenant_id == tenant.id
    end

    # The header alone names no session: another super admin's key that
    # learned the id neither reads the tenant the owner switched to nor
    # moves it.
    test "another user's session id is not read and not repointed" do
      owner_tenant = TestHelpers.create_tenant()
      other_tenant = TestHelpers.create_tenant()
      owner = TestHelpers.create_user(%{is_super_admin: true})
      other = TestHelpers.create_user(%{is_super_admin: true, current_tenant_id: other_tenant.id})
      session_id = Ecto.UUID.generate()
      :ok = SessionStore.set_tenant(session_id, owner.id, owner_tenant.id)

      conn = call_plug(with_key(other, %{role: :super_admin}), session_id)

      assert Ash.PlugHelpers.get_tenant(conn) == other_tenant.id
      owner_tenant_id = owner_tenant.id
      assert {:ok, ^owner_tenant_id} = SessionStore.get_tenant(session_id, owner.id)
    end
  end
end
