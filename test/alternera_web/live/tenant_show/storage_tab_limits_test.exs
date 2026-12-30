defmodule AlterneraWeb.TenantShow.StorageTabLimitsTest do
  @moduledoc """
  The Storage page's card of what the tenant stores against its limits, which
  a super admin edits.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.StorageUsage

  setup do
    Alternera.Licensing.put_test_override(:features, %{super_admin_bypass: true})
    tenant = create_tenant()
    {:ok, tenant: tenant}
  end

  defp open(conn, tenant, user) do
    {:ok, view, _html} =
      conn |> log_in_user(user) |> live("/tenants/#{tenant.id}?tenants_tab=storage")

    view
  end

  test "a tenant admin reads the figures and has nothing to edit", %{conn: conn, tenant: tenant} do
    StorageUsage.add(tenant.id, 45 * 1_073_741_824)
    view = open(conn, tenant, create_user(%{current_tenant_id: tenant.id}))

    assert view |> element("#storage-used-recorded_files") |> render() =~ "45 GB"
    assert view |> element("#storage-used-recorded_files") |> render() =~ "90 %"
    assert has_element?(view, "#storage-limit-recorded_files-callout")
    refute has_element?(view, "#storage-limit-documents-callout")
    refute has_element?(view, "#edit-storage-limits")
  end

  test "a limit left alone is not rounded by a save", %{conn: conn, tenant: tenant} do
    tenant =
      Ash.update!(tenant, %{documents_max_bytes: 400_000},
        action: :update_storage_limits,
        authorize?: false
      )

    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    view = open(conn, tenant, user)
    view |> element("#edit-storage-limits") |> render_click()

    view
    |> form("#storage-limits-form", %{"recorded_files_max_bytes" => "0.0000000001"})
    |> render_submit()

    tenant = Ash.reload!(tenant, authorize?: false)
    assert tenant.documents_max_bytes == 400_000
    # Next to nothing is not no limit.
    assert tenant.recorded_files_max_bytes == 1
  end

  test "a super admin changes a limit, removes one and is told of a wrong number", %{
    conn: conn,
    tenant: tenant
  } do
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    view = open(conn, tenant, user)
    view |> element("#edit-storage-limits") |> render_click()

    view
    |> form("#storage-limits-form", %{"recorded_files_max_bytes" => "-1"})
    |> render_submit()

    assert has_element?(view, "#storage-limits-error")

    view
    |> form("#storage-limits-form", %{
      "recorded_files_max_bytes" => "0.5",
      "documents_max_bytes" => "0",
      "simulation_copies_max_bytes" => ""
    })
    |> render_submit()

    refute has_element?(view, "#storage-limits-form")
    tenant = Ash.reload!(tenant, authorize?: false)
    assert tenant.recorded_files_max_bytes == 536_870_912
    assert tenant.documents_max_bytes == 0
    assert tenant.simulation_copies_max_bytes == nil
    assert view |> element("#storage-used-documents") |> render() =~ "no limit"
  end
end
