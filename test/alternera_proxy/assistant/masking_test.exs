defmodule AlterneraProxy.Assistant.MaskingTest do
  @moduledoc """
  What the assistant reads of a tenant's recorded traffic (spec 057, D1):
  its conversation key carries the user's role, but values stay masked
  unless the tenant's `assistant_data_access` is `:unmasked`, and even then
  only when the user may see them.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Mcp.ProxyTools

  @bearer "Bearer abc123"

  setup do
    tenant = create_tenant(%{mask_headers: ["authorization"]})

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/orders",
      status_code: 401,
      request_headers: %{"authorization" => @bearer},
      query_params: %{},
      response_headers: %{},
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    %{tenant: tenant, admin: admin, viewer: viewer}
  end

  defp set_level(tenant, level) do
    {:ok, tenant} =
      tenant
      |> Ash.Changeset.for_update(:update_masking, %{assistant_data_access: level})
      |> Ash.update(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
  end

  # A user authenticated with a conversation key, as `CachedApiKeyAuth`
  # leaves it.
  defp conversation_actor(user, tenant, role) do
    key = %{
      role: role,
      tenant_id: tenant.id,
      conversation_id: Ecto.UUID.generate(),
      view_unmasked: false
    }

    %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}
  end

  defp authorization_seen(actor, tenant) do
    {:ok, %{logs: [log]}} =
      ProxyTools
      |> Ash.ActionInput.for_action(:search_http_proxy_logs, %{hours: 1},
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()

    log.headers["authorization"]
  end

  test "a tenant admin's assistant reads masked at config_only and masked", ctx do
    actor = conversation_actor(ctx.admin, ctx.tenant, :tenant_admin)

    for level <- [:config_only, :masked] do
      set_level(ctx.tenant, level)
      refute MaskingAccess.unmasked?(actor, ctx.tenant.id)
      assert MaskingAccess.scope(actor, ctx.tenant.id) == ctx.tenant.id
    end

    assert authorization_seen(actor, ctx.tenant) != @bearer
  end

  test "at unmasked a tenant admin's assistant reads what the tenant admin reads", ctx do
    set_level(ctx.tenant, :unmasked)
    actor = conversation_actor(ctx.admin, ctx.tenant, :tenant_admin)

    assert MaskingAccess.scope(actor, ctx.tenant.id) == :unmasked
    assert authorization_seen(actor, ctx.tenant) == @bearer
  end

  test "at unmasked a member who may not see the values still reads masked", ctx do
    set_level(ctx.tenant, :unmasked)
    # Even with a key role above the user's own: the user side decides.
    actor = conversation_actor(ctx.viewer, ctx.tenant, :tenant_admin)

    refute MaskingAccess.unmasked?(actor, ctx.tenant.id)
  end

  test "an ordinary tenant-admin key is not affected by the level", ctx do
    set_level(ctx.tenant, :config_only)
    actor = with_api_key(ctx.admin, :tenant_admin)

    assert MaskingAccess.unmasked?(actor, ctx.tenant.id)
  end
end
