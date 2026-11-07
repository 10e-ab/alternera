defmodule AlterneraProxyWeb.TenantShow.LicenseCardTest do
  @moduledoc """
  The tenant page's Overview carries the installation's licence
  card — the one place a Free-mode admin can reach it, and where
  `Workers.LicenseExpiryChecker` links to.

  Swaps the signing key in the global application env and writes the
  singleton `installation_settings` row, hence `async: false`.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.LicenseFixtures
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.Store

  setup %{conn: conn} do
    # A Free-mode install: the seeded admin carries `is_super_admin` but no
    # bypass, so the page admits them on membership alone; the licence card
    # takes the attribute as its rule.
    Licensing.put_test_override(:pro, false)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})

    LicenseFixtures.pause_loader()
    {pub, priv} = LicenseFixtures.keypair()
    Application.put_env(:alternera_proxy, :licensing_public_key, pub)

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :licensing_public_key)
      Licensing.activate(nil)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, priv: priv}
  end

  defp overview_path(tenant), do: ~p"/tenants/#{tenant.id}?tenants_tab=overview"

  # The page navigates to its own `current_uri`, which also carries the
  # AdminReturn stamp (`admin_tenant=`), so match the parts that matter.
  defp assert_back_on_overview(view, tenant) do
    {path, flash} = assert_redirect(view)
    assert path =~ "/tenants/#{tenant.id}?"
    assert path =~ "tenants_tab=overview"
    flash
  end

  defp open_overview(conn, tenant) do
    {:ok, view, _html} = live(conn, overview_path(tenant))
    assert has_element?(view, "#license-card")
    # The tenant's own basic information still renders beside the card.
    assert has_element?(view, "#settings-card-basic")
    view
  end

  test "the card sits on the Overview", %{conn: conn, tenant: tenant} do
    view = open_overview(conn, tenant)

    assert has_element?(view, ~s(#license-state[data-state="none"]), "Free mode")
    assert has_element?(view, "#license-free-mode")
    assert has_element?(view, "#license-form")
    assert has_element?(view, "#license-apply-note", "applies immediately here")
    refute has_element?(view, "#license-remove")
  end

  test "a tenant admin without the attribute sees the card read-only", %{
    tenant: tenant,
    priv: priv
  } do
    tenant_admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, view, _html} = live(log_in_user(build_conn(), tenant_admin), overview_path(tenant))

    assert has_element?(view, "#license-card")
    refute has_element?(view, "#license-key")
    refute has_element?(view, "button", "Save license")

    # The event gate is the same rule as the hidden form: a stored key
    # survives a hand-crafted remove event from this user.
    key = LicenseFixtures.token(priv)
    :ok = Store.put_key(key)
    render_hook(view, "license_remove", %{})
    assert {:ok, ^key} = Store.fetch_key()
  end

  test "the Free edition has no card, and the settings still render", %{
    conn: conn,
    tenant: tenant
  } do
    Licensing.put_test_override(:pro_edition, false)
    {:ok, view, _html} = live(conn, overview_path(tenant))

    refute has_element?(view, "#license-card")
    assert has_element?(view, "#settings-card-basic")
  end

  test "the card is not on the other tabs", %{conn: conn, tenant: tenant} do
    for tab <- ~w(settings certificates) do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=#{tab}")
      refute has_element?(view, "#license-card")
    end
  end

  test "Verify shows the licensee without storing", %{conn: conn, tenant: tenant, priv: priv} do
    view = open_overview(conn, tenant)

    view
    |> form("#license-form", license: %{key: LicenseFixtures.token(priv)})
    |> render_change()

    view |> element("#license-verify") |> render_click()

    assert has_element?(view, ~s(#license-check[data-result="ok"]))
    assert has_element?(view, "#license-check-name", "Acme AB")
    assert has_element?(view, "#license-check-expires", "2030-01-01")
    assert has_element?(view, ~s(#license-state[data-state="none"]))
    assert {:ok, nil} = Store.fetch_key()
  end

  test "Save stores the key and the page comes back Licensed", %{
    conn: conn,
    tenant: tenant,
    priv: priv
  } do
    key = LicenseFixtures.token(priv)
    view = open_overview(conn, tenant)

    view |> form("#license-form", license: %{key: key}) |> render_submit()

    flash = assert_back_on_overview(view, tenant)
    assert flash["info"] =~ "licensed to Acme AB until 2030-01-01"
    assert {:ok, ^key} = Store.fetch_key()
    assert Licensing.pro?()

    view = open_overview(conn, tenant)
    assert has_element?(view, ~s(#license-state[data-state="valid"]), "Licensed")
    assert has_element?(view, "#license-name", "Acme AB")
    assert has_element?(view, "#license-remove")
  end

  test "Save of a bad key shows why and stores nothing", %{conn: conn, tenant: tenant} do
    view = open_overview(conn, tenant)

    view |> form("#license-form", license: %{key: "RPL1-not-a-real-key"}) |> render_submit()

    assert has_element?(view, ~s(#license-check[data-result="error"]), "This key")
    assert has_element?(view, ~s(#license-state[data-state="none"]))
    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.pro?()
  end

  test "Remove clears the key and drops back to Free mode", %{
    conn: conn,
    tenant: tenant,
    priv: priv
  } do
    assert {:ok, _license} = Licensing.install_key(LicenseFixtures.token(priv))
    view = open_overview(conn, tenant)
    assert has_element?(view, ~s(#license-state[data-state="valid"]))

    view |> element("#license-remove") |> render_click()

    flash = assert_back_on_overview(view, tenant)
    assert flash["info"] =~ "License removed"
    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.pro?()

    view = open_overview(conn, tenant)
    assert has_element?(view, ~s(#license-state[data-state="none"]), "Free mode")
  end
end
