defmodule AlterneraProxyWeb.TenantShow.SettingsTabBodyCapInForceTest do
  @moduledoc """
  The Settings page shows the body caps in force, not the raw columns.

  A tenant row saved before the maxima existed can hold a body matching cap
  or a body inspection cap above its ceiling. Traffic already uses the
  clamped value (`Settings.get_body_match_max_bytes/1`,
  `Settings.get_body_inspect_max_bytes/1`), so the inputs show the clamped
  value, the clamp alone is not an unsaved change, and saving another
  change in the section writes the clamped caps back instead of being
  refused.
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

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")
    view
  end

  test "the edit form's two inputs carry the ceilings", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert Defaults.body_inspect_max_bytes_ceiling() == 2_097_152
    assert Defaults.body_match_max_bytes_ceiling() == 1_048_576

    assert has_element?(
             view,
             "#tenant-settings-form input#tenant-settings-body-inspect-max-bytes[value='2097152']"
           )

    assert has_element?(
             view,
             "#tenant-settings-form input#tenant-settings-body-match-max-bytes[value='1048576']"
           )
  end

  test "the raw stored sizes are not shown, and the clamp is not a change", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    refute has_element?(view, "#tenant-settings-body-inspect-max-bytes[value='8388608']")
    refute has_element?(view, "#tenant-settings-body-match-max-bytes[value='4194304']")
    assert has_element?(view, "#tenant-settings-unsaved", "No unsaved changes")
  end

  test "saving another change in the section succeeds and stores the ceilings", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    view
    |> form("#tenant-settings-form", %{"form" => %{"spool_threshold_bytes" => "262144"}})
    |> render_submit()

    refute has_element?(view, "#edit-proxy-form-error")
    assert has_element?(view, "#tenant-settings-unsaved", "No unsaved changes")

    saved = stored(tenant)
    assert saved.spool_threshold_bytes == 262_144
    assert saved.body_inspect_max_bytes == 2_097_152
    assert saved.body_match_max_bytes == 1_048_576

    # The inputs show what was stored.
    assert has_element?(view, "#tenant-settings-body-inspect-max-bytes[value='2097152']")
    assert has_element?(view, "#tenant-settings-body-match-max-bytes[value='1048576']")
  end
end
