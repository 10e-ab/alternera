defmodule AlterneraProxyWeb.SystemControllerUpdateTenantLicensingTest do
  @moduledoc """
  `PATCH /api/system/tenants/:id` updates with `authorize?: false`, so the
  tenant's licence policies never run and the controller has to gate by hand.
  It does that through `Tenant.strip_unlicensed_settings/1` — the table the
  policies read — instead of a list of its own. The hand-copied list this
  replaces covered rate limits and bridging only and let the per-table
  retention fields through.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Accounts.Tenant

  setup %{conn: conn} do
    tenant =
      create_tenant(%{name: "System PATCH Licensing #{System.unique_integer([:positive])}"})

    user = create_user()

    # `OperationalApiAccess` caps the key's role at its user's current role in
    # the tenant on every call, so the key needs a membership behind it or the
    # gate refuses before any licensing question is reached.
    create_membership(user, tenant, :tenant_admin)

    api_key =
      ApiKey
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        user_id: user.id,
        name: "System PATCH Key #{System.unique_integer([:positive])}",
        role: :tenant_admin,
        expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key.__metadata__.plaintext_api_key}")
      |> put_req_header("content-type", "application/json")

    %{conn: conn, tenant: tenant}
  end

  defp unlicensed do
    AlterneraProxy.Licensing.put_test_override(:features, %{
      rate_limiting: false,
      protocol_bridging: false,
      advanced_retention: false,
      advanced_staleness: false
    })
  end

  defp licensed do
    AlterneraProxy.Licensing.put_test_override(:features, %{
      rate_limiting: true,
      protocol_bridging: true,
      advanced_retention: true,
      advanced_staleness: true
    })
  end

  defp reload(tenant), do: Tenant.get_by_id!(%{id: tenant.id}, authorize?: false)

  test "every gated settings field this endpoint accepts is dropped without its feature", %{
    conn: conn,
    tenant: tenant
  } do
    unlicensed()
    before = reload(tenant)

    response =
      patch(conn, "/api/system/tenants/#{tenant.id}", %{
        "rate_limit_enabled" => true,
        "rate_limit_http_per_second" => 7,
        "protocol_bridging" => "same_only",
        "websocket_sessions_retention" => before.websocket_sessions_retention + 3,
        "pipeline_executions_retention" => before.pipeline_executions_retention + 3,
        # Free-tier field in the same call: it must still land.
        "redaction_enabled" => !before.redaction_enabled
      })

    assert response.status == 200

    updated = reload(tenant)
    assert updated.rate_limit_enabled == before.rate_limit_enabled
    assert updated.rate_limit_http_per_second == before.rate_limit_http_per_second
    assert updated.protocol_bridging == before.protocol_bridging
    assert updated.websocket_sessions_retention == before.websocket_sessions_retention
    assert updated.pipeline_executions_retention == before.pipeline_executions_retention
    assert updated.redaction_enabled == !before.redaction_enabled
  end

  test "a gated field can be put back to its default after a licence lapse", %{
    conn: conn,
    tenant: tenant
  } do
    licensed()

    assert patch(conn, "/api/system/tenants/#{tenant.id}", %{
             "rate_limit_enabled" => true,
             "rate_limit_http_per_second" => 7,
             "protocol_bridging" => "same_only"
           }).status == 200

    stored = reload(tenant)
    assert stored.rate_limit_enabled
    assert stored.protocol_bridging == :same_only

    unlicensed()

    assert patch(conn, "/api/system/tenants/#{tenant.id}", %{
             "rate_limit_enabled" => false,
             "rate_limit_http_per_second" => nil,
             "protocol_bridging" => "any"
           }).status == 200

    reverted = reload(tenant)
    refute reverted.rate_limit_enabled
    assert reverted.rate_limit_http_per_second == nil
    assert reverted.protocol_bridging == :any
  end

  test "the gated fields land when their features are enabled", %{conn: conn, tenant: tenant} do
    licensed()
    before = reload(tenant)

    assert patch(conn, "/api/system/tenants/#{tenant.id}", %{
             "websocket_sessions_retention" => before.websocket_sessions_retention + 3
           }).status == 200

    assert reload(tenant).websocket_sessions_retention == before.websocket_sessions_retention + 3
  end

  # Disabling a tenant suspends it, and this route skips the resource's
  # policies: a tenant-admin key re-enabled a tenant a super admin had
  # disabled here as well.
  test "a tenant-admin key cannot change whether the tenant is disabled", %{
    conn: conn,
    tenant: tenant
  } do
    conn = patch(conn, "/api/system/tenants/#{tenant.id}", %{"disabled" => true})

    assert conn.status == 403
    refute Ash.get!(Tenant, tenant.id, authorize?: false).disabled
  end
end
