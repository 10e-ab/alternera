defmodule ReactiveProxy.Mcp.ObservabilityToolsNotificationsTest do
  @moduledoc """
  The MCP `acknowledge_notification` tool and its PubSub broadcast.

  Acknowledging over MCP writes the same row the web banner reads, but it used
  to do so silently: an operator with the dashboard open kept seeing a
  notification that was already acknowledged, with a dismiss button that then
  failed, until they reloaded. The broadcast is what closes that gap, so it is
  what this pins.
  """
  use ReactiveProxyWeb.ConnCase, async: true

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.Mcp.ObservabilityTools
  alias ReactiveProxy.TestHelpers

  defp system, do: ReactiveProxy.SystemActor.new()

  setup do
    tenant = TestHelpers.create_tenant()

    notification =
      Notification
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        category: :security,
        severity: :warning,
        title: "API key expiring",
        message: "An API key expires in 7 days.",
        reference_id: "api_key_expiry:#{Ecto.UUID.generate()}"
      })
      |> Ash.create!(actor: system(), tenant: tenant.id)

    {:ok, tenant: tenant, notification: notification}
  end

  test "acknowledging marks the row and tells open sessions", %{
    tenant: tenant,
    notification: notification
  } do
    Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "notifications:#{tenant.id}")

    assert {:ok, %{acknowledged: true}} =
             run(:acknowledge_notification, %{notification_id: notification.id}, tenant)

    assert_receive {:notifications_updated, tenant_id}
    assert tenant_id == tenant.id

    assert Ash.get!(Notification, notification.id, actor: system(), tenant: tenant.id).acknowledged
  end

  test "a missing notification is an error, not a broadcast", %{tenant: tenant} do
    Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "notifications:#{tenant.id}")

    assert {:error, _reason} =
             run(:acknowledge_notification, %{notification_id: Ecto.UUID.generate()}, tenant)

    refute_receive {:notifications_updated, _}, 100
  end

  describe "list_notifications" do
    # "Pending" has to mean the same thing to MCP as it does to the banner:
    # not acknowledged AND not recovered. Filtering on `acknowledged` alone
    # reported conditions that had already cleared as if they were live.
    test "a recovered notification is not listed as pending", %{
      tenant: tenant,
      notification: notification
    } do
      assert {:ok, %{notifications: [_listed]}} = run(:list_notifications, %{}, tenant)

      Ash.update!(notification, %{}, action: :resolve, actor: system(), tenant: tenant.id)

      assert {:ok, %{notifications: [], count: 0}} = run(:list_notifications, %{}, tenant)
    end

    test "include_acknowledged surfaces it, with its recovered timestamp", %{
      tenant: tenant,
      notification: notification
    } do
      Ash.update!(notification, %{}, action: :resolve, actor: system(), tenant: tenant.id)

      assert {:ok, %{notifications: [listed]}} =
               run(:list_notifications, %{include_acknowledged: true}, tenant)

      assert listed.resolved_at != nil
    end
  end

  defp run(action, args, tenant) do
    actor = %{
      tenant
      | __metadata__: Map.put(tenant.__metadata__ || %{}, :api_key, %{role: :tenant_admin})
    }

    ObservabilityTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end
end
