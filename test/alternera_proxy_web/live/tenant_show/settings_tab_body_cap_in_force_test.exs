defmodule AlterneraProxyWeb.TenantShow.SettingsTabBodyCapInForceTest do
  @moduledoc """
  The Proxy Settings card shows the body caps in force, not the raw columns.

  A tenant row saved before the maxima existed can hold a body matching cap
  or a body inspection cap above its ceiling. Traffic already uses the
  clamped value (`Settings.get_body_match_max_bytes/1`,
  `Settings.get_body_inspect_max_bytes/1`), so the read-only view and the
  edit form show the same clamped value, and saving the card unchanged
  writes it back instead of being refused.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings.Defaults

  @stored_inspect 8_388_608
  @stored_match 4_194_304

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    # Past the resource's validation: this is the row a tenant saved before
    # the maxima existed still has.
    AlterneraProxy.Repo.query!(
      "UPDATE tenants SET body_inspect_max_bytes = $1, body_match_max_bytes = $2 WHERE id = $3",
      [@stored_inspect, @stored_match, Ecto.UUID.dump!(tenant.id)]
    )

    tenant = stored(tenant)
    assert tenant.body_inspect_max_bytes == @stored_inspect
    assert tenant.body_match_max_bytes == @stored_match

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp open_card(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    view
  end

  defp open_proxy_form(conn, tenant) do
    view = open_card(conn, tenant)

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

    view
  end

  test "the edit form's two inputs carry the ceilings", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert Defaults.body_inspect_max_bytes_ceiling() == 2_097_152
    assert Defaults.body_match_max_bytes_ceiling() == 1_048_576

    assert has_element?(
             view,
             "#edit-proxy-form input#tenant-settings-body-inspect-max-bytes[value='2097152']"
           )

    assert has_element?(
             view,
             "#edit-proxy-form input#tenant-settings-body-match-max-bytes[value='1048576']"
           )
  end

  test "the read-only view shows the clamped sizes", %{conn: conn, tenant: tenant} do
    view = open_card(conn, tenant)

    assert has_element?(view, "#tenant-settings-body-inspect-cap-value", "2.0 MB")
    refute has_element?(view, "#tenant-settings-body-inspect-cap-value", "8.0 MB")

    assert has_element?(view, "#tenant-settings-body-match-cap-value", "1.0 MB")
    refute has_element?(view, "#tenant-settings-body-match-cap-value", "4.0 MB")
  end

  test "saving the card unchanged succeeds and stores the ceilings", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    view
    |> form("#edit-proxy-form")
    |> render_submit()

    refute has_element?(view, "#edit-proxy-form-error")
    refute has_element?(view, "#edit-proxy-form")

    saved = stored(tenant)
    assert saved.body_inspect_max_bytes == 2_097_152
    assert saved.body_match_max_bytes == 1_048_576

    # The read-only view the card falls back to shows what was stored.
    assert has_element?(view, "#tenant-settings-body-inspect-cap-value", "2.0 MB")
    assert has_element?(view, "#tenant-settings-body-match-cap-value", "1.0 MB")
  end
end
