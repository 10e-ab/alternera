defmodule AlterneraProxy.SSL.TrustStoreTest do
  @moduledoc """
  The trust store: the host's store as the base, Mozilla's list of removed
  roots marking it, the snapshot every dial reads, what a change takes
  away, and the flag or the turning off of a removed root, for the
  installation and for a tenant. The host's store is a test one
  (`:trust_store_host_roots`).
  """
  # async: false — swaps the VM-global trust snapshot and app-env keys.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SSL.TrustedRootsFixtures

  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.SSL.{MozillaRemovedRoots, RootCertificate, TrustedRoot, TrustStore}

  setup do
    previous = TrustStore.snapshot()

    on_exit(fn ->
      if previous, do: TrustStore.put_snapshot(previous), else: TrustStore.clear_snapshot()
      Application.delete_env(:alternera_proxy, :trust_store_host_roots)
      Application.delete_env(:alternera_proxy, :trusted_roots_removed_url)
    end)

    :ok
  end

  defp host_store(roots),
    do: Application.put_env(:alternera_proxy, :trust_store_host_roots, Enum.map(roots, & &1.der))

  defp row(root, status \\ :enabled, removed? \\ false),
    do: %{
      fingerprint_sha256: root.fingerprint_sha256,
      label: root.label,
      status: status,
      mozilla_removed: removed?
    }

  defp dropped_notification(tenant_id \\ nil),
    do:
      SystemNotifications.fetch_active(TrustStore.dropped_notification_reference(),
        tenant_id: tenant_id,
        category: :security
      )

  defp disabled_notification(tenant_id \\ nil),
    do:
      SystemNotifications.fetch_active(TrustStore.disabled_notification_reference(),
        tenant_id: tenant_id,
        category: :security
      )

  describe "MozillaRemovedRoots" do
    test "reads the report: fingerprint, name, releases and reference" do
      [a, b | _] = sample_roots()

      assert {:ok, list} = MozillaRemovedRoots.parse(removed_csv([a, b]))
      assert byte_size(list.sha256) == 64
      assert [first, second] = list.roots
      assert first.fingerprint_sha256 == a.fingerprint_sha256
      assert first.label == a.label
      assert first.removed_in == "NSS 3.132, Firefox 160"
      assert first.removal_ref =~ "bugzilla"
      assert second.fingerprint_sha256 == b.fingerprint_sha256
    end

    test "reads a quoted field holding a comma, a quote and a line break" do
      fp = String.duplicate("ab", 32)

      csv =
        ~s("Root Certificate Name","SHA-256 Fingerprint"\n) <>
          ~s("Acme, ""Global""\nRoot","#{String.upcase(fp)}"\n)

      assert {:ok, %{roots: [root]}} = MozillaRemovedRoots.parse(csv)
      assert root.label == ~s(Acme, "Global"\nRoot)
      assert root.fingerprint_sha256 == fp
      assert root.removed_in == nil
    end

    test "names the releases whether a row gives the product or the bare version" do
      fp = String.duplicate("cd", 32)

      csv =
        ~s("SHA-256 Fingerprint","NSS Release When Removed","Firefox Release When Removed"\n) <>
          ~s("#{fp}","3.123","151"\n)

      assert {:ok, %{roots: [root]}} = MozillaRemovedRoots.parse(csv)
      assert root.removed_in == "NSS 3.123, Firefox 151"
    end

    test "refuses a report without a fingerprint column, or without a row" do
      assert {:error, :unparseable} = MozillaRemovedRoots.parse(~s("Name"\n"x"\n))

      assert {:error, :no_entries} =
               MozillaRemovedRoots.parse(~s("SHA-256 Fingerprint"\n"not hex"\n))

      assert {:error, :no_entries} = MozillaRemovedRoots.parse("")
    end

    test "downloads the report from the configured source" do
      [a | _] = sample_roots()
      csv = removed_csv([a])
      url = serve(fn conn -> Plug.Conn.send_resp(conn, 200, csv) end)
      Application.put_env(:alternera_proxy, :trusted_roots_removed_url, url)

      assert {:ok, %{roots: [root]}} = MozillaRemovedRoots.fetch()
      assert root.fingerprint_sha256 == a.fingerprint_sha256
    end

    test "a source answering an error status is refused" do
      url = serve(fn conn -> Plug.Conn.send_resp(conn, 503, "down") end)
      Application.put_env(:alternera_proxy, :trusted_roots_removed_url, url)

      assert {:error, {:http_status, 503, ^url}} = MozillaRemovedRoots.fetch()
    end

    test "normalises a fingerprint written with colons and capitals" do
      hex = String.duplicate("AB", 32)

      colons =
        hex |> String.graphemes() |> Enum.chunk_every(2) |> Enum.map_join(":", &Enum.join/1)

      assert {:ok, String.downcase(hex)} == RootCertificate.normalize_fingerprint(colons)
      assert :error == RootCertificate.normalize_fingerprint("abc")
    end
  end

  describe "build/4" do
    setup do
      [a, b, c | _] = sample_roots()
      %{a: a, b: b, c: c}
    end

    test "trusts the host's store, less the roots turned off and the blocked ones", ctx do
      %{a: a, b: b, c: c} = ctx

      snapshot =
        TrustStore.build([a.der, b.der, c.der], [row(b, :disabled), row(c, :disabled)], [], [])

      assert ders(snapshot.anchors) == [a.der]

      snapshot =
        TrustStore.build([a.der, b.der], [], [%{fingerprint_sha256: b.fingerprint_sha256}], [])

      assert ders(snapshot.anchors) == [a.der]
      assert MapSet.member?(snapshot.blocked, b.fingerprint_sha256)
    end

    test "a row adds no root the host's store lacks", %{a: a, b: b} do
      snapshot = TrustStore.build([a.der], [row(a), row(b)], [], [])
      assert ders(snapshot.anchors) == [a.der]
    end

    test "flags a removed root only while it is trusted", %{a: a, b: b} do
      snapshot = TrustStore.build([a.der, b.der], [row(a, :enabled, true), row(b)], [], [])
      assert [%{fingerprint_sha256: fp}] = snapshot.flagged
      assert fp == a.fingerprint_sha256

      off = TrustStore.build([a.der, b.der], [row(a, :disabled, true)], [], [])
      assert off.flagged == []

      absent = TrustStore.build([b.der], [row(a, :enabled, true)], [], [])
      assert absent.flagged == []
    end

    test "a tenant's own distrust narrows that tenant alone, and its flag", %{a: a, b: b} do
      tenant = Ecto.UUID.generate()

      snapshot =
        TrustStore.build(
          [a.der, b.der],
          [row(a, :enabled, true)],
          [],
          [%{tenant_id: tenant, fingerprint_sha256: a.fingerprint_sha256}]
        )

      TrustStore.put_snapshot(snapshot)

      assert TrustStore.anchor_ders(nil) == [a.der, b.der]
      assert TrustStore.anchor_ders(Ecto.UUID.generate()) == [a.der, b.der]
      assert TrustStore.anchor_ders(tenant) == [b.der]
      assert MapSet.member?(TrustStore.distrusted(tenant), a.fingerprint_sha256)
      assert MapSet.size(TrustStore.distrusted(nil)) == 0

      assert [_] = TrustStore.flagged(snapshot, nil)
      assert [_] = TrustStore.flagged(snapshot, Ecto.UUID.generate())
      assert TrustStore.flagged(snapshot, tenant) == []
    end
  end

  describe "trust_removed/2" do
    setup do
      [a, b | _] = sample_roots()
      %{a: a, b: b}
    end

    test "a root turned off or a block takes trust away from every tenant", %{a: a, b: b} do
      before = TrustStore.build([a.der, b.der], [], [], [])

      assert TrustStore.trust_removed(
               before,
               TrustStore.build([a.der, b.der], [row(b, :disabled)], [], [])
             ) == :all

      assert TrustStore.trust_removed(
               before,
               TrustStore.build(
                 [a.der, b.der],
                 [],
                 [%{fingerprint_sha256: "f" <> String.duplicate("0", 63)}],
                 []
               )
             ) == :all

      assert TrustStore.trust_removed(before, before) == []
      assert TrustStore.trust_removed(TrustStore.build([a.der], [], [], []), before) == []
    end

    test "a tenant's own distrust takes trust away from that tenant", %{a: a, b: b} do
      tenant = Ecto.UUID.generate()
      before = TrustStore.build([a.der, b.der], [], [], [])

      later =
        TrustStore.build(
          [a.der, b.der],
          [],
          [],
          [%{tenant_id: tenant, fingerprint_sha256: a.fingerprint_sha256}]
        )

      assert TrustStore.trust_removed(before, later) == [tenant]
      assert TrustStore.trust_removed(later, before) == []
    end
  end

  describe "the database" do
    setup do
      [a, b, c, d | _] = sample_roots()
      host_store([a, b, c])
      %{a: a, b: b, c: c, d: d}
    end

    test "with no root known, a dial trusts the host's store", ctx do
      assert {:ok, snapshot} = TrustStore.load()
      assert ders(snapshot.anchors) == [ctx.a.der, ctx.b.der, ctx.c.der]
      assert {:ok, []} = TrustStore.list_roots()
    end

    test "a decision about a root of the host's store makes its row", ctx do
      %{a: a, b: b, c: c} = ctx

      assert {:ok, %TrustedRoot{status: :disabled, mozilla_removed: false}} =
               TrustStore.set_root_status(c.fingerprint_sha256, :disabled, changed_by: "admin")

      {:ok, roots} = TrustStore.store_roots()
      by_fp = Map.new(roots, &{&1.fingerprint_sha256, &1})

      assert map_size(by_fp) == 3
      assert %{status: :disabled, status_changed_by: "admin"} = by_fp[c.fingerprint_sha256]
      assert %{status: :enabled, id: nil} = by_fp[a.fingerprint_sha256]

      assert {:error, :unknown_root} =
               TrustStore.set_root_status(String.duplicate("e", 64), :disabled)

      {:ok, snapshot} = TrustStore.load()
      assert ders(snapshot.anchors) == [a.der, b.der]
    end

    test "the list marks the roots it names, flags the trusted ones, and keeps decisions",
         ctx do
      %{a: a, b: b, c: c, d: d} = ctx
      {:ok, _} = TrustStore.set_root_status(b.fingerprint_sha256, :disabled, note: "test")

      # d is not in the host's store: marked, never trusted, never flagged.
      list = removed_list([a, b, d])
      {:ok, rows} = TrustStore.list_roots()
      diff = TrustStore.diff(list, rows)
      assert diff.restored == []

      assert Enum.map(diff.removed, &{&1.fingerprint_sha256, &1.trusted}) == [
               {a.fingerprint_sha256, true},
               {b.fingerprint_sha256, false},
               {d.fingerprint_sha256, false}
             ]

      assert {:ok, summary} = TrustStore.apply_removed_list(list, changed_by: "admin")
      assert length(summary.removed) == 3
      assert summary.total == 3
      assert summary.disabled == []
      assert TrustStore.describe_applied(summary) =~ "trusted here: #{a.label}"

      {:ok, roots} = TrustStore.store_roots()
      by_fp = Map.new(roots, &{&1.fingerprint_sha256, &1})
      assert by_fp[a.fingerprint_sha256].mozilla_removed
      assert by_fp[a.fingerprint_sha256].mozilla_removed_in == "NSS 3.132, Firefox 160"
      assert %{mozilla_removed: true, status: :disabled} = by_fp[b.fingerprint_sha256]
      refute by_fp[c.fingerprint_sha256].mozilla_removed

      {:ok, settings} = TrustStore.settings()
      assert settings.trusted_roots_removed_list_sha256 == "list-1"
      assert settings.trusted_roots_removed_list_applied_at

      # Flag (the default): a stays trusted, and the notification says so.
      assert a.der in TrustStore.anchor_ders(nil)
      assert [%{fingerprint_sha256: fp}] = TrustStore.snapshot().flagged
      assert fp == a.fingerprint_sha256

      assert %{severity: :error, message: message} = dropped_notification()
      assert message =~ a.label

      # The same list again changes nothing.
      {:ok, rows} = TrustStore.list_roots()
      assert %{removed: [], restored: []} = TrustStore.diff(list, rows)

      # Turning it off resolves the flag.
      {:ok, _} = TrustStore.set_root_status(a.fingerprint_sha256, :disabled)
      assert dropped_notification() == nil

      # A list that no longer names a clears its mark; the decision stays.
      assert {:ok, %{restored: [restored]}} =
               TrustStore.apply_removed_list(removed_list([b, d], "list-2"))

      assert restored == a.fingerprint_sha256
      {:ok, rows} = TrustStore.list_roots()
      root_a = Enum.find(rows, &(&1.fingerprint_sha256 == a.fingerprint_sha256))
      assert %{mozilla_removed: false, mozilla_removed_in: nil, status: :disabled} = root_a
    end

    test "the disable policy turns a removed root off and says so", ctx do
      %{a: a, b: b} = ctx
      :ok = TrustStore.set_dropped_policy(:disable)

      assert {:ok, %{disabled: [label]}} = TrustStore.apply_removed_list(removed_list([a]))
      assert label == a.label

      {:ok, rows} = TrustStore.list_roots()
      root_a = Enum.find(rows, &(&1.fingerprint_sha256 == a.fingerprint_sha256))
      assert %{status: :disabled, status_changed_by: "Mozilla's list"} = root_a

      refute a.der in TrustStore.anchor_ders(nil)
      assert b.der in TrustStore.anchor_ders(nil)
      assert TrustStore.snapshot().flagged == []
      assert dropped_notification() == nil
      assert %{severity: :warning, message: message} = disabled_notification()
      assert message =~ a.label

      # Turned back on by hand, a later list leaves it on, and turns off
      # only the root it newly names.
      {:ok, _} = TrustStore.set_root_status(a.fingerprint_sha256, :enabled)

      assert {:ok, %{disabled: [label]}} =
               TrustStore.apply_removed_list(removed_list([a, b], "list-2"))

      assert label == b.label

      assert a.der in TrustStore.anchor_ders(nil)
      refute b.der in TrustStore.anchor_ders(nil)
    end

    test "switching to disable turns off the removed roots trusted now", ctx do
      %{a: a} = ctx
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a]))
      assert dropped_notification()

      :ok = TrustStore.set_dropped_policy(:disable)

      refute a.der in TrustStore.anchor_ders(nil)
      assert dropped_notification() == nil
    end

    test "a review turns off or keeps the roots it names, and nothing else", ctx do
      %{a: a, b: b, c: c, d: d} = ctx
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a, b, d]))

      assert {:error, :not_removed} =
               TrustStore.review_removed([a.fingerprint_sha256, c.fingerprint_sha256], :keep)

      assert {:error, :nothing_selected} = TrustStore.review_removed([], :disable)

      assert {:ok, [label]} =
               TrustStore.review_removed([a.fingerprint_sha256], :disable, changed_by: "admin")

      assert label == a.label
      refute a.der in TrustStore.anchor_ders(nil)

      assert {:ok, [_]} =
               TrustStore.review_removed([b.fingerprint_sha256], :keep, changed_by: "admin")

      assert b.der in TrustStore.anchor_ders(nil)
      assert TrustStore.snapshot().flagged == []
      assert dropped_notification() == nil

      {:ok, rows} = TrustStore.list_roots()
      root_b = Enum.find(rows, &(&1.fingerprint_sha256 == b.fingerprint_sha256))
      assert %{mozilla_kept: true, mozilla_kept_by: "admin"} = root_b

      # A list that stops naming b clears the keep with the mark.
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a, d], "list-2"))
      {:ok, rows} = TrustStore.list_roots()
      root_b = Enum.find(rows, &(&1.fingerprint_sha256 == b.fingerprint_sha256))
      assert %{mozilla_removed: false, mozilla_kept: false} = root_b
    end

    test "a tenant turns off the removed roots it selects", ctx do
      %{a: a, b: b, c: c} = ctx
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a, b]))

      assert {:error, :not_removed} =
               TrustStore.tenant_disable_removed(tenant.id, [c.fingerprint_sha256])

      assert {:ok, [label]} =
               TrustStore.tenant_disable_removed(tenant.id, [a.fingerprint_sha256],
                 changed_by: "tenant admin"
               )

      assert label == a.label
      refute a.der in TrustStore.anchor_ders(tenant.id)
      assert b.der in TrustStore.anchor_ders(tenant.id)
      assert %{message: message} = dropped_notification(tenant.id)
      refute message =~ a.label

      # Already off here: nothing to do.
      assert {:ok, []} = TrustStore.tenant_disable_removed(tenant.id, [a.fingerprint_sha256])
    end

    test "a tenant is flagged for the removed roots it still trusts", ctx do
      %{a: a, b: b} = ctx
      flagged_tenant = AlterneraProxy.TestHelpers.create_tenant()
      narrowed_tenant = AlterneraProxy.TestHelpers.create_tenant()

      {:ok, _} =
        TrustStore.tenant_distrust(narrowed_tenant.id, %{
          fingerprint: a.fingerprint_sha256,
          label: a.label,
          kind: :root
        })

      {:ok, _} = TrustStore.apply_removed_list(removed_list([a, b]))

      assert %{message: message, link: link} = dropped_notification(flagged_tenant.id)
      assert message =~ a.label and message =~ b.label
      assert link == "/tenants/#{flagged_tenant.id}?tenants_tab=ssl_verification"

      assert %{message: message} = dropped_notification(narrowed_tenant.id)
      assert message =~ b.label
      refute message =~ a.label
    end

    test "a tenant that turns removed roots off is narrowed alone", ctx do
      %{a: a, b: b} = ctx
      own = AlterneraProxy.TestHelpers.create_tenant()
      other = AlterneraProxy.TestHelpers.create_tenant()

      :ok = TrustStore.set_tenant_dropped_policy(own.id, :disable, changed_by: "admin")
      assert {:ok, :disable} = TrustStore.tenant_dropped_policy(own.id)

      assert {:ok, %{disabled: [], tenants_disabled: tenants_disabled}} =
               TrustStore.apply_removed_list(removed_list([a]))

      assert tenants_disabled == %{own.id => [a.label]}

      refute a.der in TrustStore.anchor_ders(own.id)
      assert b.der in TrustStore.anchor_ders(own.id)
      assert a.der in TrustStore.anchor_ders(other.id)
      assert a.der in TrustStore.anchor_ders(nil)

      {:ok, [distrust]} = TrustStore.list_tenant_distrusts(own.id)
      assert %{kind: :root, created_by: "Mozilla's list"} = distrust

      assert dropped_notification(own.id) == nil
      assert %{message: message} = disabled_notification(own.id)
      assert message =~ a.label
      assert dropped_notification(other.id)

      # Back to the installation's policy: nothing is turned back on.
      :ok = TrustStore.set_tenant_dropped_policy(own.id, :inherit)
      refute a.der in TrustStore.anchor_ders(own.id)
    end

    test "switching a tenant to disable turns off the removed roots it trusts now", ctx do
      %{a: a} = ctx
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a]))
      assert dropped_notification(tenant.id)

      :ok = TrustStore.set_tenant_dropped_policy(tenant.id, :disable)

      refute a.der in TrustStore.anchor_ders(tenant.id)
      assert a.der in TrustStore.anchor_ders(nil)
      assert dropped_notification(tenant.id) == nil
      assert disabled_notification(tenant.id)
    end

    test "a block from a PEM or a fingerprint, and a tenant's own distrust", ctx do
      %{a: a, b: b} = ctx

      assert {:ok, blocked} = TrustStore.block(%{pem: a.cert_pem, note: "compromised"})
      assert blocked.fingerprint_sha256 == a.fingerprint_sha256
      assert blocked.label == a.label

      assert {:error, %Ash.Error.Invalid{} = error} = TrustStore.block(%{pem: a.cert_pem})
      assert TrustStore.describe_error(error) =~ "already"

      assert {:error, :invalid_fingerprint} = TrustStore.block(%{fingerprint: "nope"})

      tenant = AlterneraProxy.TestHelpers.create_tenant()

      assert {:ok, distrust} =
               TrustStore.tenant_distrust(tenant.id, %{
                 fingerprint: b.fingerprint_sha256,
                 label: b.label,
                 kind: :root
               })

      {:ok, snapshot} = TrustStore.load()
      refute a.der in ders(snapshot.anchors)
      assert b.der in ders(snapshot.anchors)
      refute b.der in ders(snapshot.tenants[tenant.id].anchors)
      assert MapSet.member?(snapshot.tenants[tenant.id].distrusted, a.fingerprint_sha256)

      assert :ok = TrustStore.tenant_trust(tenant.id, distrust.id)
      assert :ok = TrustStore.unblock(blocked.id)
      {:ok, snapshot} = TrustStore.load()
      assert a.der in ders(snapshot.anchors)
      assert snapshot.tenants == %{}
    end
  end

  defp ders(anchors), do: Enum.map(anchors, fn {:cert, der, _otp} -> der end)

  # A one-route HTTP server answering every request with `respond`.
  defp serve(respond) do
    pid =
      start_supervised!(
        {Bandit,
         plug: {AlterneraProxy.ResponderPlug, respond}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/removed.csv"
  end
end
