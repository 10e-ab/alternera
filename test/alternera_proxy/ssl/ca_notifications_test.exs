defmodule AlterneraProxy.SSL.CaNotificationsTest do
  @moduledoc """
  The persistent "no active CA -> 100% HTTPS passthrough" warning is reconciled
  against the tenant's actual active-CA state: raised when there is none,
  resolved — kept as history, not destroyed — when one is active, revived on a
  recurrence, and left alone once acknowledged. Idempotent.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.SSL.CaNotifications
  alias AlterneraProxy.SSL.TenantCaProvisioner

  @ref "no_active_ca"

  defp system, do: AlterneraProxy.SystemActor.new()

  defp no_active_ca_notifications(tenant_id) do
    {:ok, notifications} =
      Notification
      |> Ash.Query.for_read(:pending_for_tenant, %{tenant_id: tenant_id},
        actor: system(),
        tenant: tenant_id
      )
      |> Ash.read()

    Enum.filter(notifications, &(&1.reference_id == @ref))
  end

  defp all_rows(tenant_id) do
    Notification
    |> Ash.Query.filter(reference_id == ^@ref)
    |> Ash.read!(actor: system(), tenant: tenant_id)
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

    # History is kept: the row is marked recovered, not deleted.
    assert [%{resolved_at: %DateTime{}}] = all_rows(tenant.id)
  end

  test "an acknowledged warning stays silent and is not duplicated" do
    tenant = create_tenant()

    assert :ok = CaNotifications.reconcile(tenant.id)
    assert [notification] = no_active_ca_notifications(tenant.id)

    notification
    |> Ash.Changeset.for_update(:acknowledge, %{acknowledged_by_id: nil},
      actor: system(),
      tenant: tenant.id
    )
    |> Ash.update!()

    assert :ok = CaNotifications.reconcile(tenant.id)
    assert [] = no_active_ca_notifications(tenant.id)
    assert [%{acknowledged: true}] = all_rows(tenant.id)
  end

  test "the warning links to the tenant's Certificates tab" do
    tenant = create_tenant()

    assert :ok = CaNotifications.reconcile(tenant.id)

    assert [%{link: link, link_text: "View Certificates"}] = no_active_ca_notifications(tenant.id)
    assert link == "/tenants/#{tenant.id}?tenants_tab=certificates"
  end
end
