defmodule AlterneraProxyWeb.JsonApi.MaskingAccessTest do
  @moduledoc """
  A log_viewer membership carrying `view_unmasked` reads recorded traffic
  unmasked through the JSON:API once the licensed `:masking_access` feature
  is on (`AlterneraProxy.MaskingAccess`), and stays masked otherwise —
  mirroring `AlterneraProxyWeb.JsonApi.TrafficMaskingTest`'s role-based
  cases for the new flag-based path.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.TestHelpers

  @bearer "Bearer abc123"

  setup do
    tenant =
      TestHelpers.create_tenant(%{
        mask_headers: ["authorization"],
        allow_filter_on_masked_data: false
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    viewer = TestHelpers.create_user(%{})
    membership = TestHelpers.create_membership(viewer, tenant, "log_viewer")

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://idp.example.com/token",
        status_code: 200,
        request_headers: %{"authorization" => @bearer},
        response_headers: %{},
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, viewer: viewer, viewer_membership: membership, exchange: exchange}
  end

  defp mint_api_key(user, tenant, attrs) do
    base = %{
      user_id: user.id,
      tenant_id: tenant.id,
      name: "test key #{System.unique_integer([:positive])}",
      role: :log_viewer,
      expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
    }

    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), actor: user, authorize?: false)
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end

  defp authed_conn(conn, user, tenant, attrs \\ %{}) do
    conn
    |> put_req_header("authorization", "Bearer #{mint_api_key(user, tenant, attrs)}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  # The KEY must ALSO carry the flag (or a tenant_admin role): a plain
  # log_viewer key does not inherit its owner's membership flag, the same
  # way it does not inherit a tenant_admin role — see
  # `AlterneraProxy.MaskingAccessTest` for the two-sided rule directly.
  test "a flagged log_viewer's key, itself flagged, reads unmasked once licensed", ctx do
    Licensing.put_test_override(:features, %{masking_access: true})

    ctx.viewer_membership
    |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.update!()

    conn = authed_conn(ctx.conn, ctx.viewer, ctx.tenant, %{view_unmasked: true})

    single =
      conn
      |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges/#{ctx.exchange.id}")
      |> json_response(200)

    assert single["data"]["attributes"]["request_headers"]["authorization"] == @bearer
  end

  test "a plain log_viewer key does not inherit its owner's membership flag", ctx do
    Licensing.put_test_override(:features, %{masking_access: true})

    ctx.viewer_membership
    |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.update!()

    conn = authed_conn(ctx.conn, ctx.viewer, ctx.tenant)

    single =
      conn
      |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges/#{ctx.exchange.id}")
      |> json_response(200)

    refute single["data"]["attributes"]["request_headers"]["authorization"] == @bearer
  end

  test "a flagged key stays masked while :masking_access is off", ctx do
    Licensing.put_test_override(:features, %{masking_access: true})

    ctx.viewer_membership
    |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.update!()

    conn = authed_conn(ctx.conn, ctx.viewer, ctx.tenant, %{view_unmasked: true})

    Licensing.put_test_override(:features, %{masking_access: false})

    single =
      conn
      |> get("/api/json/tenants/#{ctx.tenant.id}/http-exchanges/#{ctx.exchange.id}")
      |> json_response(200)

    refute single["data"]["attributes"]["request_headers"]["authorization"] == @bearer
  end
end
