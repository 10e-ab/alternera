defmodule AlterneraProxy.Workers.LicenseExpiryCheckerTest do
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog
  import AlterneraProxy.LicenseFixtures
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Workers.LicenseExpiryChecker

  @ref "license_expiry"

  setup do
    {pub, priv} = keypair()
    %{pub: pub, priv: priv, tenant: create_tenant(%{})}
  end

  defp active(tenant_id \\ nil), do: SystemNotifications.fetch_active(@ref, tenant_id: tenant_id)

  test "no key: nothing raised, and an earlier notification is resolved" do
    SystemNotifications.upsert(@ref, :warning, "stale", "stale", tenant_id: nil, broadcast: false)
    assert active()
    assert LicenseExpiryChecker.check(~D[2026-09-08]) == :resolved
    refute active()
  end

  test "a key with plenty of time left raises nothing", %{pub: pub, priv: priv} do
    capture_log(fn -> load(token(priv, %{expires: "2026-12-31"}), pub) end)
    assert LicenseExpiryChecker.check(~D[2026-09-08]) == :resolved
    refute active()
  end

  test "30 days out is a warning, 7 days out an error", %{pub: pub, priv: priv} do
    capture_log(fn -> load(token(priv, %{expires: "2026-09-30"}), pub) end)

    assert LicenseExpiryChecker.check(~D[2026-09-01]) == :raised
    n = active()
    assert n.severity == :warning
    assert n.title == "License expiring"
    assert n.message =~ "expires in 29 days (2026-09-30)"
    assert n.metadata["state"] == "expiring"
    assert n.link == "/admin?admin_tab=license"

    assert LicenseExpiryChecker.check(~D[2026-09-29]) == :raised
    n = active()
    assert n.severity == :error
    assert n.message =~ "expires tomorrow"
  end

  test "grace and expired keep an error notification up", %{pub: pub, priv: priv} do
    capture_log(fn -> load(token(priv, %{expires: "2026-09-30"}), pub) end)

    assert LicenseExpiryChecker.check(~D[2026-10-05]) == :raised
    n = active()
    assert n.severity == :error
    assert n.title == "License expired"
    assert n.message =~ "stay on for 10 more day(s) of grace"

    assert LicenseExpiryChecker.check(~D[2026-11-01]) == :raised
    n = active()
    assert n.message =~ "grace period has passed"
    assert n.message =~ "Free mode"
    assert n.metadata["state"] == "expired"
  end

  test "a rejected key is reported with its reason", %{pub: pub} do
    {_pub, other_priv} = keypair()
    capture_log(fn -> load(token(other_priv), pub) end)
    assert LicenseExpiryChecker.check(~D[2026-09-08]) == :raised
    n = active()
    assert n.severity == :error
    assert n.title == "License key rejected"
    assert n.message =~ "signature does not match"
    assert n.message =~ "until a valid key is entered"
  end

  test "perform/1 runs the check for today" do
    assert LicenseExpiryChecker.perform(%Oban.Job{}) == :ok
  end

  describe "scope" do
    setup do
      :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, SystemNotifications.topic())
      :ok
    end

    test "licensed: one installation-scoped :license row linking to the admin panel", %{
      pub: pub,
      priv: priv,
      tenant: tenant
    } do
      capture_log(fn -> load(token(priv, %{expires: "2026-09-30"}), pub) end)
      assert LicenseExpiryChecker.check(~D[2026-09-20]) == :raised
      n = active(nil)
      assert n.category == :license
      assert n.link == "/admin?admin_tab=license"
      refute active(tenant.id)
      assert_receive {:notifications_updated, :installation}
    end

    test "Free mode: the same row, linking to the seeded admin's tenant page", %{
      pub: pub,
      tenant: tenant
    } do
      # A rejected key leaves the installation in Free mode; the suite's
      # compile-time :pro flag has to be off for the worker to see that.
      Licensing.put_test_override(:pro, false)
      admin = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
      {_pub, other_priv} = keypair()
      capture_log(fn -> load(token(other_priv), pub) end)

      assert LicenseExpiryChecker.check(~D[2026-09-08]) == :raised
      n = active(nil)
      assert n.title == "License key rejected"
      assert n.category == :license
      assert n.link == "/tenants/#{admin.current_tenant_id}?tenants_tab=overview"
      refute active(tenant.id)
    end

    test "a fixed key resolves the row and announces it", %{pub: pub, priv: priv} do
      SystemNotifications.upsert(@ref, :error, "stale", "stale",
        tenant_id: nil,
        category: :license,
        broadcast: false
      )

      capture_log(fn -> load(token(priv, %{expires: "2030-01-01"}), pub) end)
      assert LicenseExpiryChecker.check(~D[2026-09-08]) == :resolved
      refute active(nil)
      assert_receive {:notifications_updated, :installation}
    end
  end
end
