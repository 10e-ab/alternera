defmodule AlterneraProxyWeb.NotificationsOrderTest do
  @moduledoc """
  The tenant Notifications tab listed rows newest first while the banner
  sorts worst first, so an error could sit under a newer info. Both tabs now
  list pending rows first, worst severity first, newest first.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Notification

  defp system, do: AlterneraProxy.SystemActor.new()

  defp create_notification(tenant, ref, severity) do
    # inserted_at is microsecond-resolution; make the order unambiguous.
    Process.sleep(2)

    Notification
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      category: :security,
      severity: severity,
      title: "Order #{ref}",
      message: "Row #{ref}.",
      reference_id: "order_#{ref}"
    })
    |> Ash.create!(actor: system(), tenant: tenant.id)
  end

  defp positions(html, needles) do
    Enum.map(needles, fn needle ->
      {pos, _} = :binary.match(html, needle)
      pos
    end)
  end

  test "pending errors come before newer infos, and acknowledged rows last", %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    create_notification(tenant, "old_error", :error)
    acknowledged = create_notification(tenant, "acked_error", :error)

    acknowledged
    |> Ash.Changeset.for_update(:acknowledge, %{acknowledged_by_id: admin.id},
      actor: system(),
      tenant: tenant.id
    )
    |> Ash.update!()

    create_notification(tenant, "new_info", :info)

    {:ok, _view, html} =
      live(log_in_user(conn, admin), "/tenants/#{tenant.id}?tenants_tab=notifications")

    assert positions(html, ["Order old_error", "Order new_info", "Order acked_error"]) ==
             Enum.sort(
               positions(html, ["Order old_error", "Order new_info", "Order acked_error"])
             )
  end
end
