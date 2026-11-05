defmodule AlterneraProxy.Workers.TrustedRootsUpdateCheckerTest do
  @moduledoc """
  The scheduled check of Mozilla's list of removed roots: when it runs, and
  what applying a list that names a new root leads to. The download is
  injected; the host's store is a test one (`:trust_store_host_roots`).
  """
  # async: false — swaps the VM-global trust snapshot and app-env keys.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SSL.TrustedRootsFixtures

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.SSL.TrustStore
  alias AlterneraProxy.Workers.TrustedRootsUpdateChecker

  @now ~U[2026-11-05 03:23:00Z]

  setup do
    previous = TrustStore.snapshot()

    on_exit(fn ->
      if previous, do: TrustStore.put_snapshot(previous), else: TrustStore.clear_snapshot()
      Application.delete_env(:alternera_proxy, :trust_store_host_roots)
    end)

    Licensing.put_test_override(:features, %{scheduled_trust_updates: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    [a, b, c | _] = sample_roots()
    Application.put_env(:alternera_proxy, :trust_store_host_roots, [a.der, b.der, c.der])
    {:ok, _} = TrustStore.apply_removed_list(removed_list([c], "first"))

    %{a: a, b: b, c: c}
  end

  defp fetch_with(list) do
    fn ->
      {:ok, rows} = TrustStore.list_roots()
      {:ok, %{list: list, diff: TrustStore.diff(list, rows)}}
    end
  end

  defp notification,
    do:
      SystemNotifications.fetch_active(TrustStore.dropped_notification_reference(),
        tenant_id: nil,
        category: :security
      )

  test "does nothing while the interval is off, or not licensed" do
    assert TrustedRootsUpdateChecker.run(@now, fn -> flunk("fetched") end) == :off

    :ok = TrustStore.set_check_interval(:daily)
    Licensing.put_test_override(:features, %{scheduled_trust_updates: false})
    assert TrustedRootsUpdateChecker.run(@now, fn -> flunk("fetched") end) == :not_licensed
  end

  test "runs when the interval has passed, and not before" do
    assert TrustedRootsUpdateChecker.due?(:daily, nil, @now)
    assert TrustedRootsUpdateChecker.due?(:daily, DateTime.add(@now, -21, :hour), @now)
    refute TrustedRootsUpdateChecker.due?(:daily, DateTime.add(@now, -12, :hour), @now)
    refute TrustedRootsUpdateChecker.due?(:weekly, DateTime.add(@now, -3, :day), @now)
    assert TrustedRootsUpdateChecker.due?(:monthly, DateTime.add(@now, -30, :day), @now)
  end

  test "a list naming a new root is applied, and the root still trusted is flagged", ctx do
    :ok = TrustStore.set_check_interval(:weekly)
    newer = removed_list([ctx.a, ctx.c], "newer")

    assert TrustedRootsUpdateChecker.run(@now, fetch_with(newer)) == :applied

    {:ok, settings} = TrustStore.settings()
    assert settings.trusted_roots_removed_list_sha256 == "newer"
    assert DateTime.compare(settings.trusted_roots_last_checked_at, @now) == :eq
    assert settings.trusted_roots_last_check_result =~ "1 root newly removed by Mozilla"

    note = notification()
    assert note.severity == :error
    assert note.message =~ ctx.a.label
    assert note.link == "/admin?admin_tab=trusted_roots"

    # Still trusted: the flag policy takes nothing away.
    assert ctx.a.der in TrustStore.anchor_ders(nil)

    # Not due again a day later.
    assert TrustedRootsUpdateChecker.run(DateTime.add(@now, 1, :day), fetch_with(newer)) ==
             :not_due
  end

  test "with the disable policy the removed root is turned off", ctx do
    :ok = TrustStore.set_dropped_policy(:disable)
    newer = removed_list([ctx.a, ctx.c], "newer")

    assert TrustedRootsUpdateChecker.check(@now, fetch_with(newer)) == :applied
    refute ctx.a.der in TrustStore.anchor_ders(nil)
    assert notification() == nil

    {:ok, settings} = TrustStore.settings()
    assert settings.trusted_roots_last_check_result =~ "turned off: #{ctx.a.label}"
  end

  test "a list naming nothing new is recorded and not applied", ctx do
    same = removed_list([ctx.c], "same")
    assert TrustedRootsUpdateChecker.check(@now, fetch_with(same)) == :current

    {:ok, settings} = TrustStore.settings()
    assert settings.trusted_roots_removed_list_sha256 == "first"
    assert settings.trusted_roots_last_check_result =~ "names nothing new"
  end

  test "a failed download is recorded and applies nothing" do
    url = "https://example.invalid/removed.csv"

    assert TrustedRootsUpdateChecker.check(@now, fn ->
             {:error, {:http_status, 503, url}}
           end) == :failed

    {:ok, settings} = TrustStore.settings()
    assert settings.trusted_roots_last_check_result =~ "answered HTTP 503"
  end
end
