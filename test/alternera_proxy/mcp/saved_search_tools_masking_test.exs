defmodule AlterneraProxy.Mcp.SavedSearchToolsMaskingTest do
  @moduledoc """
  `run_saved_search` runs the tree through the caller's masking scope, as the
  Search page does: a masked header value cannot be matched by a viewer who
  may not see it, and is matched for one who may (a tenant-admin key of a
  tenant admin, `AlterneraProxy.MaskingAccess`).
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Mcp.SavedSearchTools

  @bearer "Bearer abc123-secret"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        allow_filter_on_masked_data: false
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    ListFixtures.create_http_exchange(tenant, %{
      url: "https://idp.example.test/token",
      request_headers: %{"authorization" => @bearer, "user-agent" => "test-client"}
    })

    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    {:ok,
     tenant: tenant,
     admin: with_api_key(admin, :tenant_admin),
     viewer: with_api_key(viewer, :log_viewer)}
  end

  defp run(action, args, actor, tenant) do
    SavedSearchTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  # Each caller saves and runs their own search for the same masked value.
  defp run_header_search(actor, tenant) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{
          "field" => "headers",
          "operator" => "eq",
          "value" => %{"key" => "authorization", "value" => @bearer}
        }
      ]
    }

    {:ok, saved} =
      run(
        :create_saved_search,
        %{name: "Bearer", search_type: "http", query: query},
        actor,
        tenant
      )

    run(:run_saved_search, %{id: saved.id, hours: 1}, actor, tenant)
  end

  test "a masked header value is matched only by a caller who may see it", ctx do
    assert {:ok, %{count: 1, logs: [log]}} = run_header_search(ctx.admin, ctx.tenant)
    assert log.headers["authorization"] == @bearer

    assert {:ok, %{count: 0, logs: []}} = run_header_search(ctx.viewer, ctx.tenant)
  end

  test "rows come back masked for a viewer", ctx do
    {:ok, saved} =
      run(
        :create_saved_search,
        %{name: "All", search_type: "http", query: %{"combinator" => "and"}},
        ctx.viewer,
        ctx.tenant
      )

    assert {:ok, %{logs: [log]}} =
             run(:run_saved_search, %{id: saved.id, hours: 1}, ctx.viewer, ctx.tenant)

    refute log.headers["authorization"] == @bearer
  end
end
