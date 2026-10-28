defmodule AlterneraProxyWeb.TenantShowNotificationsTabTest do
  @moduledoc """
  Coverage for the per-tenant Notifications tab at
  `/tenants/:id?tenants_tab=notifications`.

  The tab reads every notification a tenant has ever had — acknowledged and
  resolved rows stay listed as history — so the list only grows. These tests
  pin the pagination that bounds it, and that the header count keeps reporting
  the whole list rather than the visible page.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Notification

  defp system, do: AlterneraProxy.SystemActor.new()

  defp create_notification(tenant, overrides) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          category: :certificate_expiry,
          severity: :warning,
          title: "Tenant CA certificate expiring",
          message: "The tenant CA certificate expires in 14 days.",
          reference_id: "cert_expiry:tenant_cert:#{Ecto.UUID.generate()}"
        },
        overrides
      )

    Notification
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(actor: system(), tenant: tenant.id)
  end

  # Notifications are ordered newest first, so the oldest row is the one pushed
  # off page 1 — that is the row page 2 has to be holding.
  defp create_notifications(tenant, count) do
    Enum.map(1..count, fn n ->
      # inserted_at is microsecond-resolution; make the ordering unambiguous
      # rather than relying on same-microsecond inserts.
      Process.sleep(2)

      create_notification(tenant, %{
        title: "Tenant notice #{String.pad_leading(to_string(n), 2, "0")}"
      })
    end)
  end

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "notif-tab-#{unique_id}@test.com",
        name: "Notification Tab User #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=notifications"

  test "the empty state reads as no notifications", %{conn: conn, tenant: tenant} do
    {:ok, _view, html} = live(conn, path(tenant))

    assert html =~ "No notifications"
    refute html =~ "data-palette-pagination"
    assert html =~ "tenant-notifications-empty"
  end

  test "a full page shows no pagination control", %{conn: conn, tenant: tenant} do
    create_notifications(tenant, 10)

    {:ok, view, _html} = live(conn, path(tenant))

    assert has_element?(view, "#tenant-notifications-count", "10")
    refute has_element?(view, "[data-palette-pagination]")
  end

  test "an eleventh notification splits the list across two pages", %{
    conn: conn,
    tenant: tenant
  } do
    notifications = create_notifications(tenant, 11)
    oldest = List.first(notifications)
    newest = List.last(notifications)

    {:ok, view, _html} = live(conn, path(tenant))

    assert has_element?(view, "#tenant-notification-#{newest.id}")
    refute has_element?(view, "#tenant-notification-#{oldest.id}")
    assert has_element?(view, "[data-palette-pagination]")

    view
    |> element("[data-palette-pagination] button[phx-value-page='2']")
    |> render_click()

    assert has_element?(view, "#tenant-notification-#{oldest.id}")
    refute has_element?(view, "#tenant-notification-#{newest.id}")
  end

  test "the header count reports the whole list, not the visible page", %{
    conn: conn,
    tenant: tenant
  } do
    create_notifications(tenant, 11)

    {:ok, view, _html} = live(conn, path(tenant))

    # Ten rows are on screen; the badge still says eleven.
    assert has_element?(view, "#tenant-notifications-count", "11")

    rows =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#tenant-notifications-list > div")

    assert Enum.count(rows) == 10
  end

  test "another tenant's notifications are not listed", %{conn: conn, tenant: tenant} do
    create_notification(tenant, %{title: "Mine"})

    other_tenant = create_tenant()
    create_notification(other_tenant, %{title: "Not mine"})

    {:ok, _view, html} = live(conn, path(tenant))

    assert html =~ "Mine"
    refute html =~ "Not mine"
  end
end
