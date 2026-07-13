defmodule ReactiveProxy.SSL.CaNotificationsTest do
  @moduledoc """
  The persistent "no active CA -> 100% HTTPS passthrough" warning is reconciled
  against the tenant's actual active-CA state: created when there is none,
  resolved (destroyed) when one is active. Idempotent.
  """
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.SSL.CaNotifications
  alias ReactiveProxy.SSL.TenantCaProvisioner

  @ref "no_active_ca"

  defp system, do: ReactiveProxy.SystemActor.new()

  defp no_active_ca_notifications(tenant_id) do
    {:ok, notifications} =
      Notification.pending_for_tenant(tenant_id, actor: system(), tenant: tenant_id)

    Enum.filter(notifications, &(&1.reference_id == @ref))
  end

  test "creates a warning when the tenant has no active CA (idempotently)" do
    tenant = create_tenant()

    assert :ok = CaNotifications.reconcile(tenant.id)

    assert [notification] = no_active_ca_notifications(tenant.id)
    assert notification.category == :security
    assert notification.severity == :warning
    assert notification.title =~ "No active CA"

    assert notification.message =~ "100% passthrough" or
             notification.message =~ "tunneled through"

    # Second reconcile must not create a duplicate.
    assert :ok = CaNotifications.reconcile(tenant.id)
    assert [_only_one] = no_active_ca_notifications(tenant.id)
  end

  test "resolves the warning once the tenant has an active CA" do
    tenant = create_tenant()

    assert :ok = CaNotifications.reconcile(tenant.id)
    assert [_notification] = no_active_ca_notifications(tenant.id)

    assert {:ok, _cert} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)

    assert :ok = CaNotifications.reconcile(tenant.id)
    assert [] = no_active_ca_notifications(tenant.id)
  end
end
