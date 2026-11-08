defmodule AlterneraProxyWeb.AdminLicenseTabTest do
  @moduledoc """
  The Admin panel's License tab renders `AlterneraProxyWeb.Components.LicenseCard`
  over `AlterneraProxy.Licensing.status/0` and drives verify / save / remove.

  Loading a key means swapping the signing key in the global application env
  and touching the `persistent_term` licence plus the singleton
  `installation_settings` row, which every other test process would see,
  hence `async: false`. The `:pro` / `:features` overrides are process-scoped
  and would not by themselves need it.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.LicenseFixtures
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.Store

  @license_tab "#license-tab"
  @license_path "/admin?admin_tab=license"

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])

    super_admin =
      create_user(%{
        email: "admin-license-#{unique_id}@test.com",
        name: "Admin License #{unique_id}",
        is_super_admin: true
      })

    LicenseFixtures.pause_loader()
    {pub, priv} = LicenseFixtures.keypair()
    Application.put_env(:alternera_proxy, :licensing_public_key, pub)

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :licensing_public_key)
      Licensing.activate(nil)
    end)

    {:ok, conn: log_in_user(conn, super_admin), priv: priv}
  end

  # `AdminLive.mount/3` admits a super admin only while `:super_admin_bypass`
  # is enabled, and that feature falls back to `pro?()`. Pinning it on while
  # `:pro` is off is the only way to look at the panel of an unlicensed install.
  defp force_free_mode do
    global = Application.get_env(:alternera_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :super_admin_bypass, true))
    Licensing.put_test_override(:pro, false)
  end

  # Makes a signed key this node's licence without touching the database.
  defp load_license(priv, overrides) do
    Licensing.activate(LicenseFixtures.token(priv, overrides))
  end

  defp open_license_tab(conn) do
    {:ok, view, _html} = live(conn, @license_path)
    assert has_element?(view, @license_tab)
    view
  end

  defp paste_key(view, key) do
    view |> form("#license-form", license: %{key: key}) |> render_change()
    view
  end

  test "the Free edition has no License tab", %{conn: conn} do
    force_free_mode()
    Licensing.put_test_override(:pro_edition, false)

    {:ok, view, _html} = live(conn, "/admin")
    refute has_element?(view, "#admin-nav-license")
    assert has_element?(view, "#admin-nav-users")

    # A direct link lands on the default tab rather than on an empty page.
    {:ok, view, _html} =
      conn |> live(@license_path) |> follow_redirect(conn, "/admin?admin_tab=tenants")

    refute has_element?(view, @license_tab)
    assert has_element?(view, "#admin-tenants-table")
  end

  test "the tab is reachable from the tab bar", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/admin")
    refute has_element?(view, @license_tab)

    render_click(view, "switch_tab", %{"tab" => "license"})
    assert_patch(view, @license_path)
    assert has_element?(view, @license_tab)
  end

  test "renders Free mode when no key is loaded and :pro is off", %{conn: conn} do
    force_free_mode()
    view = open_license_tab(conn)

    assert has_element?(view, ~s(#license-state[data-state="none"]), "Free mode")
    assert has_element?(view, "#license-free-mode", "This installation runs in Free mode.")
    assert has_element?(view, "#license-none-note", "Paste a license key below")
    assert has_element?(view, "#license-apply-note", "applies immediately here")
    assert has_element?(view, "#license-form")
    refute has_element?(view, "#license-remove")
    refute has_element?(view, "#license-details")
  end

  test "renders the configuration note when licensed without a key", %{conn: conn} do
    # config/test.exs sets `:pro` to true, so this is the suite's default.
    view = open_license_tab(conn)

    assert has_element?(
             view,
             ~s(#license-state[data-state="configured"]),
             "Licensed by configuration"
           )

    assert has_element?(view, "#license-config-licensed", "through configuration")
    refute has_element?(view, "#license-free-mode")
  end

  test "renders the licensee and expiry of a loaded key", %{conn: conn, priv: priv} do
    # The fixture's defaults: lic_test / Acme AB / issued 2026-01-01 / expires 2030-01-01.
    load_license(priv, %{})

    view = open_license_tab(conn)

    assert has_element?(view, ~s(#license-state[data-state="valid"]), "Licensed")
    assert has_element?(view, "#license-name", "Acme AB")
    assert has_element?(view, "#license-id", "lic_test")
    assert has_element?(view, "#license-issued", "2026-01-01")
    assert has_element?(view, "#license-expires", "2030-01-01")
    assert has_element?(view, "#license-expires", "days left")
    assert has_element?(view, "#license-scope", "All features")
    assert has_element?(view, "#license-apply-note", "needs one restart")
    assert has_element?(view, "#license-remove")
    refute has_element?(view, "#license-none-note")
  end

  test "a key in its grace period says how long features stay on", %{conn: conn, priv: priv} do
    expired = Date.add(Date.utc_today(), -3)

    load_license(priv, %{
      id: "lic_grace",
      issued: nil,
      expires: Date.to_iso8601(expired),
      features: ["metrics", "variables"]
    })

    view = open_license_tab(conn)

    assert has_element?(view, ~s(#license-state[data-state="grace"]), "In grace period")
    assert has_element?(view, "#license-expires", "expired 3 days ago")
    assert has_element?(view, "#license-issued", "—")
    assert has_element?(view, "#license-scope", "metrics, variables")
    # grace_days (14) + days_left (-3)
    assert has_element?(view, "#license-grace-note", "for 12 days more")
  end

  test "a rejected stored key shows why and offers the form", %{conn: conn} do
    Licensing.activate("RPL1-not-a-real-key")

    view = open_license_tab(conn)

    assert has_element?(view, ~s(#license-state[data-state="invalid"]), "Key rejected")
    assert has_element?(view, "#license-invalid-note", "Save a corrected key, or remove this one")
    assert has_element?(view, "#license-form")
    assert has_element?(view, "#license-remove")
    refute has_element?(view, "#license-details")
  end

  test "Verify shows the pasted key's licensee without storing it", %{conn: conn, priv: priv} do
    force_free_mode()
    view = open_license_tab(conn)

    view
    |> paste_key(LicenseFixtures.token(priv, %{name: "Verified Only AB"}))
    |> element("#license-verify")
    |> render_click()

    assert has_element?(view, ~s(#license-check[data-result="ok"]), "not saved")
    assert has_element?(view, "#license-check-name", "Verified Only AB")
    assert has_element?(view, "#license-check-expires", "2030-01-01")
    assert has_element?(view, "#license-check-scope", "All features")

    # Still Free mode: nothing reached the store or the running licence.
    assert has_element?(view, ~s(#license-state[data-state="none"]))
    assert {:ok, nil} = Store.fetch_key()
    assert %{state: :none} = Licensing.status()
  end

  test "Verify names the problem with a bad key", %{conn: conn} do
    view = open_license_tab(conn)

    view
    |> paste_key("not a key")
    |> element("#license-verify")
    |> render_click()

    assert has_element?(
             view,
             ~s(#license-check[data-result="error"]),
             "does not start with RPL1-"
           )

    assert {:ok, nil} = Store.fetch_key()
  end

  test "Save stores the key and the badge flips to Licensed", %{conn: conn, priv: priv} do
    force_free_mode()
    key = LicenseFixtures.token(priv)
    view = open_license_tab(conn)
    assert has_element?(view, ~s(#license-state[data-state="none"]))

    view |> form("#license-form", license: %{key: key}) |> render_submit()

    flash = assert_redirect(view, @license_path)
    assert flash["info"] =~ "licensed to Acme AB until 2030-01-01"

    assert {:ok, ^key} = Store.fetch_key()
    assert %{state: :valid} = Licensing.status()

    view = open_license_tab(conn)
    assert has_element?(view, ~s(#license-state[data-state="valid"]), "Licensed")
    assert has_element?(view, "#license-name", "Acme AB")
    assert has_element?(view, "#license-remove")
  end

  test "Save of a bad key shows why and stores nothing", %{conn: conn} do
    {_pub, other_priv} = LicenseFixtures.keypair()
    view = open_license_tab(conn)

    view
    |> form("#license-form", license: %{key: LicenseFixtures.token(other_priv)})
    |> render_submit()

    assert has_element?(
             view,
             ~s(#license-check[data-result="error"]),
             "signature does not match the AlterneraProxy signing key"
           )

    assert has_element?(view, ~s(#license-state[data-state="configured"]))
    assert {:ok, nil} = Store.fetch_key()
    assert %{state: :configured} = Licensing.status()
  end

  test "Save of an empty textarea asks for a key", %{conn: conn} do
    view = open_license_tab(conn)

    view |> form("#license-form", license: %{key: "   "}) |> render_submit()

    assert has_element?(
             view,
             ~s(#license-check[data-result="error"]),
             "Paste a license key first"
           )

    assert {:ok, nil} = Store.fetch_key()
  end

  test "Remove clears the stored key", %{conn: conn, priv: priv} do
    assert {:ok, _license} = Licensing.install_key(LicenseFixtures.token(priv))
    view = open_license_tab(conn)
    assert has_element?(view, ~s(#license-state[data-state="valid"]))

    view |> element("#license-remove") |> render_click()

    flash = assert_redirect(view, @license_path)
    assert flash["info"] =~ "License removed"

    assert {:ok, nil} = Store.fetch_key()
    assert %{state: :configured} = Licensing.status()

    view = open_license_tab(conn)

    assert has_element?(
             view,
             ~s(#license-state[data-state="configured"]),
             "Licensed by configuration"
           )

    refute has_element?(view, "#license-remove")
  end
end
