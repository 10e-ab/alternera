defmodule ReactiveProxyWeb.Plugs.McpSessionTenantTest do
  @moduledoc """
  A disabled tenant is not a usable MCP context: whatever source resolves it
  (pinned key, session, default, membership fallback), the request proceeds
  with NO tenant set, and a user parked on a disabled tenant is re-homed to
  an enabled membership — mirroring `LiveUserAuth`'s web-side gate.
  """
  use ReactiveProxy.DataCase, async: true

  import Plug.Test

  alias ReactiveProxy.TestHelpers
  alias ReactiveProxyWeb.Plugs.McpSessionTenant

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
end
