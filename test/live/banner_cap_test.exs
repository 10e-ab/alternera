defmodule AlterneraProxyWeb.BannerCapTest do
  @moduledoc """
  The banner rendered one bar per pending notification with no limit, so a
  handful of expiring certificates pushed the page below the fold. It now
  shows three and an overflow line counting the rest.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Notification

  defp create_notification(tenant, n) do
    Notification
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      category: :certificate_expiry,
      severity: :warning,
      title: "Banner cap test #{n}",
      message: "Row #{n}.",
      reference_id: "banner_cap_test_#{n}"
    })
    |> Ash.create!(actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)
  end

  test "more than three pending rows collapse into an overflow line", %{conn: conn} do
    tenant = create_tenant()
    member = create_user(%{current_tenant_id: tenant.id})
    Enum.each(1..5, &create_notification(tenant, &1))

    {:ok, view, html} = live(log_in_user(conn, member), "/monitor")

    bars = Regex.scan(~r/data-persistent-notification=/, html)
    assert length(bars) == 3

    assert view |> element("#persistent-notifications-overflow") |> render() =~
             "2 more notifications"
  end

  test "three or fewer rows show no overflow line", %{conn: conn} do
    tenant = create_tenant()
    member = create_user(%{current_tenant_id: tenant.id})
    Enum.each(1..3, &create_notification(tenant, &1))

    {:ok, view, _html} = live(log_in_user(conn, member), "/monitor")

    refute has_element?(view, "#persistent-notifications-overflow")
  end
end
