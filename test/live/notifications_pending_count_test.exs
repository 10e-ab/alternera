defmodule AlterneraProxyWeb.NotificationsPendingCountTest do
  @moduledoc """
  The count pill on both Notifications tabs counted every row, acknowledged
  and recovered ones included, while the banner shows only pending rows. The
  pill now counts pending rows and says so.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  require Ash.Query

  alias AlterneraProxy.Accounts.Notification

  defp system, do: AlterneraProxy.SystemActor.new()

  defp create_notification(tenant_id, ref, overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant_id,
          category: :certificate_expiry,
          severity: :warning,
          title: "Pending count #{ref}",
          message: "Row #{ref}.",
          reference_id: "pending_count_#{ref}"
        },
        overrides
      )

    changeset = Ash.Changeset.for_create(Notification, :create, attrs)

    if tenant_id,
      do: Ash.create!(changeset, actor: system(), tenant: tenant_id),
      else: Ash.create!(changeset, actor: system())
  end

  test "the tenant tab counts pending rows only", %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    create_notification(tenant.id, 1)
    acknowledged = create_notification(tenant.id, 2)

    acknowledged
    |> Ash.Changeset.for_update(:acknowledge, %{acknowledged_by_id: admin.id},
      actor: system(),
      tenant: tenant.id
    )
    |> Ash.update!()

    recovered = create_notification(tenant.id, 3)

    recovered
    |> Ash.Changeset.for_update(:resolve, %{}, actor: system(), tenant: tenant.id)
    |> Ash.update!()

    {:ok, view, _html} =
      live(log_in_user(conn, admin), "/tenants/#{tenant.id}?tenants_tab=notifications")

    assert view |> element("#tenant-notifications-count") |> render() =~ "1 pending"
  end

  test "the installation tab counts pending rows only", %{conn: conn} do
    enable_super_admin_bypass!()

    Notification
    |> Ash.Query.filter(is_nil(tenant_id))
    |> Ash.bulk_destroy!(:destroy, %{}, actor: system(), return_errors?: true)

    home = create_tenant()
    super_admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    create_notification(nil, "inst_1")
    acknowledged = create_notification(nil, "inst_2")

    acknowledged
    |> Ash.Changeset.for_update(:acknowledge, %{acknowledged_by_id: super_admin.id},
      actor: system()
    )
    |> Ash.update!()

    {:ok, view, _html} = live(log_in_user(conn, super_admin), "/admin?admin_tab=notifications")

    assert view |> element("#installation-notifications-count") |> render() =~ "1 pending"
  end
end
