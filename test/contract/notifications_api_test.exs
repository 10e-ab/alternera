defmodule AlterneraProxy.Contract.NotificationsApiTest do
  @moduledoc """
  The JSON:API acknowledge route, `PATCH /api/tenants/:tenant_id/notifications/:id`.

  It shares the `:acknowledge` action with the web banner and the MCP tool, and
  that action's `acknowledged_by_id` argument is nullable — an API key has no
  user to credit, and requiring one would make this route unusable by the very
  authentication it ships with. That is a deliberate trade-off with a real
  cost: an acknowledgement made this way records no person. These tests pin
  both halves of it so the audit-trail behavior cannot change silently.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.SystemActor

  setup %{conn: conn} do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    admin_user =
      AlterneraProxy.TestHelpers.create_user(%{
        role: :tenant_admin,
        current_tenant_id: tenant.id
      })

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          user_id: admin_user.id,
          name: "Notifications contract key",
          expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create(tenant: tenant.id)

    notification =
      Notification
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        category: :security,
        severity: :warning,
        title: "Contract notification",
        message: "Acknowledge me",
        reference_id: "contract_test:#{System.unique_integer([:positive])}"
      })
      |> Ash.create!(actor: SystemActor.new(), tenant: tenant.id)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, tenant: tenant, notification: notification, admin_user: admin_user}
  end

  defp reload(notification, tenant) do
    Ash.get!(Notification, notification.id, actor: SystemActor.new(), tenant: tenant.id)
  end

  defp patch_acknowledge(conn, tenant, notification, attributes) do
    patch(
      conn,
      "/api/tenants/#{tenant.id}/notifications/#{notification.id}",
      %{
        "data" => %{
          "type" => "notification",
          "id" => notification.id,
          "attributes" => attributes
        }
      }
    )
  end

  test "acknowledging without a user succeeds and records nobody", %{
    conn: conn,
    tenant: tenant,
    notification: notification
  } do
    conn = patch_acknowledge(conn, tenant, notification, %{})

    assert json_response(conn, 200)

    acknowledged = reload(notification, tenant)
    assert acknowledged.acknowledged
    assert acknowledged.acknowledged_at != nil

    # The documented cost of the nullable argument: an API-key caller leaves
    # no person on the record.
    assert acknowledged.acknowledged_by_id == nil
  end

  test "a supplied user is recorded", %{
    conn: conn,
    tenant: tenant,
    notification: notification,
    admin_user: admin_user
  } do
    conn = patch_acknowledge(conn, tenant, notification, %{"acknowledged_by_id" => admin_user.id})

    assert json_response(conn, 200)

    acknowledged = reload(notification, tenant)
    assert acknowledged.acknowledged
    assert acknowledged.acknowledged_by_id == admin_user.id
  end
end
