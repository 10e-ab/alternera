defmodule AlterneraProxy.Workers.ApiKeyExpiryCheckerTest do
  @moduledoc """
  An API key fails closed the moment `expires_at` passes — the auth check is
  `expires_at > now() and not disabled`, with no grace period — and the only
  symptom is a 401 that names neither the key nor the expiry. These cover the
  warning that now precedes it.
  """
  use AlterneraProxy.DataCase, async: false

  require Ash.Query
  import Ash.Expr
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Workers.ApiKeyExpiryChecker

  setup do
    tenant = create_tenant(%{})
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
  end

  defp run, do: ApiKeyExpiryChecker.perform(%Oban.Job{})

  defp key_expiring_in(user, tenant, days) do
    key = create_api_key(user, tenant, %{expires_at: DateTime.add(DateTime.utc_now(), 365, :day)})
    set_expiry(key, days)
    key
  end

  # The :create action refuses an expires_at in the past, and renewal has to
  # move it too, so both go straight to the row.
  defp set_expiry(key, days) do
    expires_at =
      DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.to_naive()

    AlterneraProxy.Repo.query!(
      "UPDATE api_keys SET expires_at = $1 WHERE id = $2",
      [expires_at, Ecto.UUID.dump!(key.id)]
    )

    key
  end

  defp set_expiry_hours(key, hours) do
    expires_at = DateTime.utc_now() |> DateTime.add(hours, :hour) |> DateTime.to_naive()

    AlterneraProxy.Repo.query!(
      "UPDATE api_keys SET expires_at = $1 WHERE id = $2",
      [expires_at, Ecto.UUID.dump!(key.id)]
    )

    key
  end

  # Live rows only. A key that was renewed or removed keeps its notification
  # as recovered history rather than having it deleted, so "retired" means no
  # UNRESOLVED row.
  defp api_key_notifications do
    Notification
    |> Ash.Query.filter(expr(category == :security and is_nil(resolved_at)))
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&String.starts_with?(&1.reference_id, "api_key_expiry:"))
  end

  defp recovered_api_key_notifications do
    Notification
    |> Ash.Query.filter(expr(category == :security and not is_nil(resolved_at)))
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&String.starts_with?(&1.reference_id, "api_key_expiry:"))
  end

  describe "warning thresholds" do
    test "warns about a key inside the 30-day window", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 10)

      assert :ok = run()

      assert [notification] = api_key_notifications()
      assert notification.reference_id == "api_key_expiry:#{key.id}"
      assert notification.severity == :warning
      assert notification.title == "API key expiring"
      assert notification.message =~ "expires in"
      assert notification.tenant_id == tenant.id
      assert notification.link == "/tenants/#{tenant.id}?tenants_tab=api"
    end

    test "escalates to :error inside the 7-day window", %{tenant: tenant, user: user} do
      key_expiring_in(user, tenant, 3)

      assert :ok = run()

      assert [%{severity: :error, title: "API key expiring"}] = api_key_notifications()
    end

    test "reports a key that already expired", %{tenant: tenant, user: user} do
      key_expiring_in(user, tenant, -2)

      assert :ok = run()

      assert [notification] = api_key_notifications()
      assert notification.severity == :error
      assert notification.title == "API key expired"
      assert notification.message =~ "expired"
      assert notification.message =~ "401"
    end

    test "stays quiet for a key outside the window", %{tenant: tenant, user: user} do
      key_expiring_in(user, tenant, 90)

      assert :ok = run()

      assert api_key_notifications() == []
    end

    test "ignores a disabled key", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 3)

      key
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      assert :ok = run()

      assert api_key_notifications() == []
    end

    # The assistant's conversation keys live a day and renew on the next turn;
    # nobody can see or replace them, so a warning would always be wrong.
    test "ignores an assistant conversation key, and retires a warning raised for one", %{
      tenant: tenant,
      user: user
    } do
      admin = create_user(%{is_super_admin: true})

      {:ok, conversation} =
        Conversation.start(%{tenant_id: tenant.id}, actor: admin)

      key = key_expiring_in(user, tenant, 0)
      normal = key_expiring_in(user, tenant, 10)

      # Raised before conversation keys were left out.
      assert :ok = run()
      assert length(api_key_notifications()) == 2

      AlterneraProxy.Repo.query!(
        "UPDATE api_keys SET conversation_id = $1 WHERE id = $2",
        [Ecto.UUID.dump!(conversation.id), Ecto.UUID.dump!(key.id)]
      )

      assert :ok = run()

      assert [notification] = api_key_notifications()
      assert notification.reference_id == "api_key_expiry:" <> normal.id
      assert [retired] = recovered_api_key_notifications()
      assert retired.reference_id == "api_key_expiry:" <> key.id
    end
  end

  describe "resolution" do
    test "retires the notification once the key is renewed", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 3)

      assert :ok = run()
      assert [_] = api_key_notifications()

      set_expiry(key, 365)

      assert :ok = run()
      assert api_key_notifications() == []
      assert [_kept_as_history] = recovered_api_key_notifications()
    end

    # The trap: retiring sets `resolved_at`, which no upsert clears — it is not
    # in `upsert_fields`. A raise that went straight to `Ash.create` would
    # refresh a retired row while leaving it resolved, so it stayed filtered
    # out of every read: invisible and unacknowledgeable forever.
    test "a key that re-enters the window is visible again", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 3)

      assert :ok = run()
      assert [_] = api_key_notifications()

      set_expiry(key, 365)
      assert :ok = run()
      assert api_key_notifications() == []

      set_expiry(key, 3)
      assert :ok = run()

      assert [revived] = api_key_notifications()
      assert revived.resolved_at == nil
      assert revived.acknowledged == false
      assert recovered_api_key_notifications() == []
    end

    test "upserts rather than duplicating across runs", %{tenant: tenant, user: user} do
      key_expiring_in(user, tenant, 10)

      assert :ok = run()
      assert :ok = run()

      assert [_single] = api_key_notifications()
    end

    test "leaves other :security notifications alone", %{tenant: tenant, user: user} do
      key_expiring_in(user, tenant, 10)

      # SSL.CaNotifications writes "no_active_ca" under the same category; the
      # sweep must key off the api_key_expiry: prefix, not the category alone.
      Ash.create!(
        Notification,
        %{
          tenant_id: tenant.id,
          category: :security,
          severity: :warning,
          title: "No active CA",
          message: "unrelated",
          reference_id: "no_active_ca"
        },
        authorize?: false,
        tenant: tenant.id
      )

      assert :ok = run()
      assert [_] = api_key_notifications()

      assert Notification
             |> Ash.Query.filter(expr(reference_id == "no_active_ca"))
             |> Ash.read!(authorize?: false)
             |> length() == 1
    end
  end

  # DateTime.diff/3 truncates toward zero, so everything inside the day either
  # side of expiry reports 0 days. Deciding "expired" on that count titled a
  # dead key "expires today" while its requests were already 401ing.
  describe "the day around expiry" do
    test "a key that lapsed hours ago reads as expired", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 5)
      set_expiry_hours(key, -3)

      assert :ok = run()

      assert [notification] = api_key_notifications()
      assert notification.title == "API key expired"
      assert notification.severity == :error
      assert notification.message =~ "expired today"
      assert notification.message =~ "401"
    end

    test "a key with hours left still reads as expiring", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 5)
      set_expiry_hours(key, 6)

      assert :ok = run()

      assert [notification] = api_key_notifications()
      assert notification.title == "API key expiring"
      assert notification.message =~ "expires today"
      refute notification.message =~ "expired"
    end
  end

  describe "installation-scoped keys" do
    test "a key with no tenant notifies at tenant_id: nil", %{user: user} do
      key =
        AlterneraProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(:create, %{
          user_id: user.id,
          tenant_id: nil,
          name: "Installation key",
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        })
        |> Ash.create!(authorize?: false)

      set_expiry(key, 5)

      assert :ok = run()

      assert [notification] = api_key_notifications()
      assert notification.tenant_id == nil

      # Not the installation notifications tab: that is where this
      # notification is already being read, so linking there sent the
      # operator back to the page they were standing on. A tenantless key is
      # a super-admin key, managed on its owner's own API keys page.
      assert notification.link == "/settings?settings_tab=api"
    end

    # `broadcast(nil)` used to be a no-op, so a super admin watching the
    # banner learned about a tenantless key's expiry only on the next reload.
    test "announces on the installation topic", %{user: user} do
      key =
        AlterneraProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(:create, %{
          user_id: user.id,
          tenant_id: nil,
          name: "Broadcasting installation key",
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        })
        |> Ash.create!(authorize?: false)

      set_expiry(key, 5)

      Phoenix.PubSub.subscribe(
        AlterneraProxy.PubSub,
        SystemNotifications.topic()
      )

      assert :ok = run()

      assert_receive {:notifications_updated, :installation}
    end
  end

  describe "acknowledged notifications" do
    test "are left alone and reported as skipped, without an error", %{
      tenant: tenant,
      user: user
    } do
      key_expiring_in(user, tenant, 5)

      assert :ok = run()
      assert [notification] = api_key_notifications()

      notification
      |> Ash.Changeset.for_update(:acknowledge, %{acknowledged_by_id: user.id})
      |> Ash.update!(
        authorize?: false,
        tenant: tenant.id,
        actor: AlterneraProxy.SystemActor.new()
      )

      # The upsert is conditional on `acknowledged == false`, so it matches no
      # rows and ash_postgres raises StaleRecord. That is the acknowledgement
      # working, not a failure: it must not reach logs/error.log every run.
      # Both modules, module-scoped: the checker emits the summary asserted
      # below, `SystemNotifications` the failure line refuted above it — and
      # the primary level is global, so raising that unmutes the whole suite.
      audible = [
        AlterneraProxy.Workers.ApiKeyExpiryChecker,
        AlterneraProxy.Monitoring.SystemNotifications
      ]

      Enum.each(audible, &Logger.put_module_level(&1, :info))

      log =
        try do
          ExUnit.CaptureLog.capture_log(fn -> assert :ok = run() end)
        after
          Enum.each(audible, &Logger.delete_module_level/1)
        end

      refute log =~ "Failed to upsert notification"
      assert log =~ "1 acknowledged"

      # Still exactly one row, still acknowledged, not resurrected.
      assert [%{acknowledged: true}] = api_key_notifications()

      # And the key is still in the active set, so the sweep must not delete it.
      assert length(api_key_notifications()) == 1
    end
  end

  describe "sweeping across tenants" do
    test "resolves a stale row for a tenant with no expiring keys left", %{
      tenant: tenant,
      user: user
    } do
      other_tenant = create_tenant(%{})
      other_user = create_user(%{current_tenant_id: other_tenant.id})

      key_expiring_in(user, tenant, 5)
      other_key = key_expiring_in(other_user, other_tenant, 5)

      assert :ok = run()
      assert length(api_key_notifications()) == 2

      # The second tenant's only expiring key goes away entirely. Its
      # notification has to be swept by a pass driven from the FIRST tenant's
      # keys, which is why the sweep reads globally rather than per tenant.
      Ash.destroy!(other_key, authorize?: false, tenant: other_tenant.id)

      assert :ok = run()

      assert [remaining] = api_key_notifications()
      assert remaining.tenant_id == tenant.id
    end

    test "resolves when the key is deleted", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 5)

      assert :ok = run()
      assert [_] = api_key_notifications()

      Ash.destroy!(key, authorize?: false, tenant: tenant.id)

      assert :ok = run()
      assert api_key_notifications() == []
    end
  end

  describe "scheduling" do
    test "dedupes only against incomplete runs" do
      # Deduping on completed jobs would swallow the next cron tick; only an
      # overlapping run should be refused.
      assert get_in(ApiKeyExpiryChecker.__opts__(), [:unique, :states]) == :incomplete
    end
  end

  describe "broadcasts" do
    test "announces a new notification, then stays quiet while nothing changes", %{
      tenant: tenant,
      user: user
    } do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "notifications:#{tenant.id}")
      key_expiring_in(user, tenant, 20)

      assert :ok = run()
      assert_receive {:notifications_updated, _}, 500

      # Same key, same day, same rendered text: a second run has nothing new to
      # tell a LiveView, and must not make it reload its notification list.
      assert :ok = run()
      refute_receive {:notifications_updated, _}, 200
    end

    test "announces a severity change", %{tenant: tenant, user: user} do
      key = key_expiring_in(user, tenant, 20)

      assert :ok = run()
      assert [%{severity: :warning}] = api_key_notifications()

      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "notifications:#{tenant.id}")
      set_expiry(key, 3)

      assert :ok = run()

      assert_receive {:notifications_updated, _}, 500
      assert [%{severity: :error}] = api_key_notifications()
    end
  end
end
