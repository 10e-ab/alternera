defmodule AlterneraWeb.TrustedRootsUiTest do
  @moduledoc """
  The trusted roots screens: Admin → Trusted roots for the host's store,
  the roots Mozilla removed from it and the blocklist, and a tenant's own
  section on its SSL Verification tab. The host's store is a test one
  (`:trust_store_host_roots`).

  `async: false`: every write rebuilds the VM-global trust snapshot.
  """
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.SSL.TrustedRootsFixtures

  alias Alternera.Licensing
  alias Alternera.SSL.TrustStore

  @admin "/admin?admin_tab=trusted_roots"
  @tab "#trusted-roots-tab"

  setup do
    previous = TrustStore.snapshot()

    on_exit(fn ->
      if previous, do: TrustStore.put_snapshot(previous), else: TrustStore.clear_snapshot()
      Licensing.delete_test_override(:features)
      Application.delete_env(:alternera, :trust_store_host_roots)
      Application.delete_env(:alternera, :trusted_roots_removed_url)
    end)

    [a, b, c, d, e | _] = sample_roots()
    Application.put_env(:alternera, :trust_store_host_roots, [a.der, b.der, c.der, d.der])
    {:ok, snapshot} = TrustStore.load()
    TrustStore.put_snapshot(snapshot)

    %{a: a, b: b, c: c, d: d, e: e}
  end

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  defp super_admin(conn) do
    id = System.unique_integer([:positive])

    user =
      create_user(%{email: "roots-#{id}@test.com", name: "Roots #{id}", is_super_admin: true})

    {log_in_user(conn, user), user}
  end

  describe "Admin → Trusted roots" do
    setup %{conn: conn} do
      features(%{super_admin_bypass: true, multi_user: true, scheduled_trust_updates: true})
      {conn, _user} = super_admin(conn)
      %{conn: conn}
    end

    test "lists the host's roots, and says Mozilla's removed list is not loaded", %{
      conn: conn,
      a: a
    } do
      {:ok, view, _html} = live(conn, @admin)

      assert has_element?(view, "#{@tab}-root-#{a.fingerprint_sha256}")
      assert render(element(view, "#{@tab}-removed-list")) =~ "not been checked"
      assert has_element?(view, "#{@tab}-not-checked")
      refute has_element?(view, "#{@tab}-mozilla-#{a.fingerprint_sha256}")
      assert has_element?(view, "#{@tab}-toggle-#{a.fingerprint_sha256}[aria-checked=true]")
    end

    test "turning a root off takes it out of every dial's anchors", %{conn: conn, a: a} do
      {:ok, view, _html} = live(conn, @admin)
      der = a.der
      assert der in TrustStore.anchor_ders(nil)

      view |> element("#{@tab}-toggle-#{a.fingerprint_sha256}") |> render_click()

      assert has_element?(view, "#{@tab}-toggle-#{a.fingerprint_sha256}[aria-checked=false]")
      refute der in TrustStore.anchor_ders(nil)

      view |> element("#{@tab}-toggle-#{a.fingerprint_sha256}") |> render_click()
      assert der in TrustStore.anchor_ders(nil)
    end

    test "a root turned off shows under Turned off and stays under All", %{
      conn: conn,
      a: a,
      b: b
    } do
      {:ok, view, _html} = live(conn, @admin)

      view |> element("#{@tab}-toggle-#{a.fingerprint_sha256}") |> render_click()

      view |> element("#{@tab}-filter-disabled") |> render_click()
      assert has_element?(view, "#{@tab}-toggle-#{a.fingerprint_sha256}[aria-checked=false]")
      refute has_element?(view, "#{@tab}-root-#{b.fingerprint_sha256}")

      view |> element("#{@tab}-filter-all") |> render_click()
      assert has_element?(view, "#{@tab}-root-#{a.fingerprint_sha256}")
      assert has_element?(view, "#{@tab}-root-#{b.fingerprint_sha256}")
      refute has_element?(view, "#{@tab}-filter-removed")
    end

    test "a row still holding the retired removed status shows as turned off", %{
      conn: conn,
      a: a
    } do
      {:ok, _} = TrustStore.set_root_status(a.fingerprint_sha256, :disabled)

      Alternera.Repo.query!(
        "UPDATE trusted_roots SET status = 'removed' WHERE fingerprint_sha256 = $1",
        [a.fingerprint_sha256]
      )

      {:ok, view, _html} = live(conn, @admin)
      view |> element("#{@tab}-filter-disabled") |> render_click()
      assert has_element?(view, "#{@tab}-toggle-#{a.fingerprint_sha256}[aria-checked=false]")
    end

    test "search narrows the list", %{conn: conn, a: a, b: b} do
      {:ok, view, _html} = live(conn, @admin)

      view |> element("#{@tab}-search-form") |> render_change(%{"search" => a.label})
      assert has_element?(view, "#{@tab}-root-#{a.fingerprint_sha256}")
      refute has_element?(view, "#{@tab}-root-#{b.fingerprint_sha256}")
    end

    test "blocks a certificate by fingerprint and unblocks it", %{conn: conn, c: c} do
      {:ok, view, _html} = live(conn, @admin)

      view
      |> form("#{@tab}-block-form", block: %{certificate: "not a fingerprint"})
      |> render_submit()

      assert render(element(view, "#{@tab}-block-form-error")) =~ "64 hex digits"

      view
      |> form("#{@tab}-block-form",
        block: %{certificate: c.fingerprint_sha256, label: "Bad CA", note: "test"}
      )
      |> render_submit()

      assert MapSet.member?(TrustStore.distrusted(nil), c.fingerprint_sha256)
      {:ok, [blocked]} = TrustStore.list_blocked()
      assert has_element?(view, "#{@tab}-blocked-#{blocked.id}")

      view |> element("#{@tab}-blocked-unblock-#{blocked.id}") |> render_click()
      refute MapSet.member?(TrustStore.distrusted(nil), c.fingerprint_sha256)
    end

    test "the schedule saves, and is refused without the licence", %{conn: conn} do
      {:ok, view, _html} = live(conn, @admin)

      view |> element("#{@tab}-schedule-weekly") |> render_click()
      assert {:ok, %{trusted_roots_check_interval: :weekly}} = TrustStore.settings()
      assert has_element?(view, "#{@tab}-schedule-weekly[aria-checked=true]")

      features(%{super_admin_bypass: true, multi_user: true, scheduled_trust_updates: false})
      {:ok, view, _html} = live(conn, @admin)
      assert has_element?(view, "#{@tab}-schedule-daily[disabled]")
      assert has_element?(view, "#{@tab}-schedule-unlicensed")
    end

    test "Check for update marks the removed roots and opens them, nothing turned off", ctx do
      %{conn: conn, a: a, b: b, e: e} = ctx
      csv = removed_csv([a, e])

      start_supervised!(
        {Bandit,
         plug: {Alternera.ResponderPlug, &Plug.Conn.send_resp(&1, 200, csv)},
         port: 0,
         ip: :loopback,
         startup_log: false}
      )
      |> ThousandIsland.listener_info()
      |> then(fn {:ok, {_ip, port}} ->
        Application.put_env(
          :alternera,
          :trusted_roots_removed_url,
          "http://127.0.0.1:#{port}/removed.csv"
        )
      end)

      {:ok, view, _html} = live(conn, @admin)
      view |> element("#{@tab}-check-update") |> render_click()
      render_async(view)

      # The table opens on the roots it marked; e is not in the host's store.
      assert has_element?(view, "#{@tab}-update-done")
      assert has_element?(view, "#{@tab}-filter-mozilla_removed[aria-checked=true]")
      assert has_element?(view, "#{@tab}-root-#{a.fingerprint_sha256}")
      refute has_element?(view, "#{@tab}-root-#{b.fingerprint_sha256}")
      refute has_element?(view, "#{@tab}-root-#{e.fingerprint_sha256}")
      assert render(element(view, "#{@tab}-mozilla-#{a.fingerprint_sha256}")) =~ "Removed by"
      assert has_element?(view, "#{@tab}-flagged")
      refute has_element?(view, "#{@tab}-not-checked")
      assert a.der in TrustStore.anchor_ders(nil)

      view |> element("#{@tab}-check-update") |> render_click()
      render_async(view)
      assert render(element(view, "#{@tab}-update-done")) =~ "nothing new"
    end

    test "the review turns off some removed roots and keeps others", ctx do
      %{conn: conn, a: a, b: b, c: c} = ctx
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a, b, c]))
      {:ok, view, _html} = live(conn, @admin)

      # Review opens the filter with every flagged root selected.
      view |> element("#{@tab}-review-flagged") |> render_click()
      assert render(element(view, "#{@tab}-selected-count")) =~ "3 selected"

      view |> element("#{@tab}-clear-selection") |> render_click()
      view |> element("#{@tab}-select-#{a.fingerprint_sha256}") |> render_click()
      view |> element("#{@tab}-review-disable") |> render_click()

      refute a.der in TrustStore.anchor_ders(nil)
      assert b.der in TrustStore.anchor_ders(nil)

      view |> element("#{@tab}-select-#{b.fingerprint_sha256}") |> render_click()
      view |> element("#{@tab}-review-keep") |> render_click()

      assert b.der in TrustStore.anchor_ders(nil)
      assert render(element(view, "#{@tab}-kept-#{b.fingerprint_sha256}")) =~ "kept trusted"
      assert [%{fingerprint_sha256: fp}] = TrustStore.snapshot().flagged
      assert fp == c.fingerprint_sha256
      assert render(element(view, "#{@tab}-flagged")) =~ "A root Mozilla removed"
    end

    test "a root Mozilla removed is flagged, and turning it off clears the flag", ctx do
      %{conn: conn, a: a, b: b} = ctx
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a]))
      {:ok, view, _html} = live(conn, @admin)

      assert render(element(view, "#{@tab}-flagged")) =~ "A root Mozilla removed"

      view |> element("#{@tab}-filter-mozilla_removed") |> render_click()
      assert has_element?(view, "#{@tab}-root-#{a.fingerprint_sha256}")
      refute has_element?(view, "#{@tab}-root-#{b.fingerprint_sha256}")

      view |> element("#{@tab}-toggle-#{a.fingerprint_sha256}") |> render_click()
      refute has_element?(view, "#{@tab}-flagged")
    end

    test "the removed-root policy saves, and turning off applies at once", ctx do
      %{conn: conn, a: a} = ctx
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a]))
      {:ok, view, _html} = live(conn, @admin)

      view |> element("#{@tab}-policy-disable") |> render_click()

      assert {:ok, %{trusted_roots_dropped_policy: :disable}} = TrustStore.settings()
      assert has_element?(view, "#{@tab}-policy-disable[aria-checked=true]")
      refute a.der in TrustStore.anchor_ders(nil)
      refute has_element?(view, "#{@tab}-flagged")
    end

    test "the blocklist form empties after a block", %{conn: conn, c: c} do
      {:ok, view, _html} = live(conn, @admin)

      view
      |> form("#{@tab}-block-form", block: %{certificate: c.fingerprint_sha256})
      |> render_change()

      view
      |> form("#{@tab}-block-form", block: %{certificate: c.fingerprint_sha256})
      |> render_submit()

      refute render(element(view, "#{@tab}-block-form-certificate")) =~ c.fingerprint_sha256
    end
  end

  describe "a tenant's SSL Verification tab" do
    setup %{conn: conn} do
      features(%{super_admin_bypass: true, multi_user: true})
      tenant = create_tenant()
      id = System.unique_integer([:positive])
      user = create_user(%{email: "tadmin-#{id}@test.com", name: "Tenant admin #{id}"})
      create_membership(user, tenant, "tenant_admin")
      %{conn: log_in_user(conn, user), tenant: tenant, user: user}
    end

    defp section, do: "#ssl-verification-tab-trusted-roots"

    test "a tenant admin turns a root off for the tenant alone", %{
      conn: conn,
      tenant: tenant,
      a: a
    } do
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")
      der = a.der

      view |> element("#{section()}-toggle-#{a.fingerprint_sha256}") |> render_click()

      assert has_element?(view, "#{section()}-toggle-#{a.fingerprint_sha256}[aria-checked=false]")
      refute der in TrustStore.anchor_ders(tenant.id)
      assert der in TrustStore.anchor_ders(nil)

      view |> element("#{section()}-toggle-#{a.fingerprint_sha256}") |> render_click()
      assert der in TrustStore.anchor_ders(tenant.id)
    end

    test "a removed root is marked and flagged; Turn it off narrows this tenant", %{
      conn: conn,
      tenant: tenant,
      a: a,
      b: b
    } do
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a]))
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

      assert has_element?(view, "#{section()}-mozilla-#{a.fingerprint_sha256}")
      assert has_element?(view, "#{section()}-flagged")
      assert has_element?(view, "#{section()}-policy-inherit[aria-checked=true]")

      view |> element("#{section()}-show-mozilla_removed") |> render_click()
      refute has_element?(view, "#{section()}-root-#{b.fingerprint_sha256}")

      view |> element("#{section()}-policy-disable") |> render_click()

      assert has_element?(view, "#{section()}-policy-disable[aria-checked=true]")
      refute has_element?(view, "#{section()}-flagged")
      refute has_element?(view, "#{section()}-flagged")
      refute a.der in TrustStore.anchor_ders(tenant.id)
      assert a.der in TrustStore.anchor_ders(nil)
    end

    test "a tenant turns off the removed roots it selects", %{conn: conn, tenant: tenant} = ctx do
      %{a: a, b: b} = ctx
      {:ok, _} = TrustStore.apply_removed_list(removed_list([a, b]))
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

      view |> element("#{section()}-review-flagged") |> render_click()
      view |> element("#{section()}-clear-selection") |> render_click()
      view |> element("#{section()}-select-#{a.fingerprint_sha256}") |> render_click()
      view |> element("#{section()}-disable-selected") |> render_click()

      refute a.der in TrustStore.anchor_ders(tenant.id)
      assert b.der in TrustStore.anchor_ders(tenant.id)
      assert a.der in TrustStore.anchor_ders(nil)
      assert render(element(view, "#{section()}-flagged")) =~ "A root Mozilla removed"
    end

    test "a tenant blocks a certificate for itself", %{conn: conn, tenant: tenant, c: c} do
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

      view
      |> form("#{section()}-block-form", block: %{certificate: c.cert_pem})
      |> render_submit()

      assert MapSet.member?(TrustStore.distrusted(tenant.id), c.fingerprint_sha256)
      refute MapSet.member?(TrustStore.distrusted(nil), c.fingerprint_sha256)
    end

    # A developer writes pipelines, not the tenant's trust. The role changes
    # without the reload a real demotion sends: the handler's own check.
    test "a tenant admin made a developer while the page is open changes nothing", %{
      conn: conn,
      tenant: tenant,
      user: user,
      a: a,
      c: c
    } do
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

      Alternera.MaskingFixtures.set_role_unannounced(user, tenant, "developer")

      view |> element("#{section()}-toggle-#{a.fingerprint_sha256}") |> render_click()

      view
      |> form("#{section()}-block-form", block: %{certificate: c.cert_pem})
      |> render_submit()

      view
      |> with_target(section())
      |> render_hook("set_dropped_policy", %{"policy" => "disable"})

      assert render(view) =~
               "You don&#39;t have permission to change this tenant&#39;s trusted roots"

      assert a.der in TrustStore.anchor_ders(tenant.id)
      refute MapSet.member?(TrustStore.distrusted(tenant.id), c.fingerprint_sha256)
      assert {:ok, []} = TrustStore.list_tenant_distrusts(tenant.id)
      assert has_element?(view, "#{section()}-toggle-#{a.fingerprint_sha256}[aria-checked=true]")
    end

    test "a root the installation turned off cannot be switched on here", %{
      conn: conn,
      tenant: tenant,
      a: a
    } do
      {:ok, _} = TrustStore.set_root_status(a.fingerprint_sha256, :disabled)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

      assert has_element?(view, "#{section()}-toggle-#{a.fingerprint_sha256}[disabled]")
    end

    test "a root blocked for the tenant shows as off and is not switched here", %{
      conn: conn,
      tenant: tenant,
      a: a
    } do
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

      view
      |> form("#{section()}-block-form", block: %{certificate: a.fingerprint_sha256})
      |> render_submit()

      assert has_element?(
               view,
               "#{section()}-toggle-#{a.fingerprint_sha256}[aria-checked=false][disabled]"
             )

      assert has_element?(view, "#{section()}-show-off", "Turned off (1)")

      # Turning the same root off as well is refused in words, not as a crash.
      view
      |> form("#{section()}-block-form", block: %{certificate: a.fingerprint_sha256})
      |> render_submit()

      assert render(element(view, "#{section()}-block-form-error")) =~ "already"
    end

    test "a root on the installation's blocklist shows as off here", %{
      conn: conn,
      tenant: tenant,
      a: a
    } do
      {:ok, _} = TrustStore.block(%{fingerprint: a.fingerprint_sha256, label: "Bad"})
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

      assert has_element?(
               view,
               "#{section()}-toggle-#{a.fingerprint_sha256}[aria-checked=false][disabled]"
             )
    end
  end

  test "without super_admin_bypass a super admin manages the installation's list on the tenant tab",
       %{conn: conn, a: a} do
    features(%{super_admin_bypass: false, multi_user: false})
    {conn, user} = super_admin(conn)
    tenant = create_tenant()
    create_membership(user, tenant, "tenant_admin")

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

    tab = "#ssl-verification-tab-installation-trusted-roots"
    assert has_element?(view, "#{tab}-root-#{a.fingerprint_sha256}")
    refute has_element?(view, "#ssl-verification-tab-trusted-roots")
  end
end
