defmodule AlterneraProxyWeb.SetupLiveLicenseTest do
  @moduledoc """
  The optional licence key on the first-run setup page. Swaps the signing
  key in the global application env and writes the singleton
  `installation_settings` row, hence `async: false`; the rest of the setup
  page's tests stay async in `SetupLiveTest`.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.LicenseFixtures
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.Store

  @password "brand-new-password"

  setup do
    # A Free-mode install, which is what an unlicensed first run is.
    Licensing.put_test_override(:pro, false)

    LicenseFixtures.pause_loader()
    {pub, priv} = LicenseFixtures.keypair()
    Application.put_env(:alternera_proxy, :licensing_public_key, pub)

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :licensing_public_key)
      Licensing.activate(nil)
    end)

    user = create_user(%{is_super_admin: true})
    admin = Ash.Seed.update!(user, %{setup_pending: true})

    {:ok, admin: admin, priv: priv}
  end

  defp sign_in(identity, password) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read_one(authorize?: false)
  end

  test "the Free edition asks for no key and claims as before", %{conn: conn, admin: admin} do
    Licensing.put_test_override(:pro_edition, false)
    {:ok, view, html} = live(conn, "/setup")

    refute has_element?(view, "#setup_form_license_key")
    refute html =~ "Optional. Paste it now or later on the tenant page."
    assert has_element?(view, "#setup_form_username[value='admin'][readonly]")

    view
    |> form("#setup-form", setup_form: %{password: @password, password_confirmation: @password})
    |> render_submit()

    flash = assert_redirect(view, "/sign-in")
    assert flash["info"] == "Password set — sign in with your new password"
    assert {:ok, nil} = Store.fetch_key()
    assert {:ok, %User{setup_pending: false} = signed_in} = sign_in("admin", @password)
    assert signed_in.id == admin.id
  end

  test "the key is optional and says so", %{conn: conn} do
    {:ok, view, html} = live(conn, "/setup")

    assert has_element?(view, "#setup_form_license_key")
    assert html =~ "Optional. Paste it now or later on the tenant page."
    assert has_element?(view, "#setup_form_username[value='admin'][readonly]")
    refute has_element?(view, "#setup-license-check")
  end

  test "a blank key claims in Free mode exactly as before", %{conn: conn, admin: admin} do
    {:ok, view, _html} = live(conn, "/setup")

    view
    |> form("#setup-form",
      setup_form: %{license_key: "", password: @password, password_confirmation: @password}
    )
    |> render_submit()

    flash = assert_redirect(view, "/sign-in")
    assert flash["info"] == "Password set — sign in with your new password"

    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.pro?()
    assert {:ok, %User{setup_pending: false} = signed_in} = sign_in("admin", @password)
    assert signed_in.id == admin.id
  end

  test "a bad key blocks the claim and names the problem", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/setup")

    view
    |> form("#setup-form",
      setup_form: %{
        license_key: "RPL1-not-a-real-key",
        password: @password,
        password_confirmation: @password
      }
    )
    |> render_submit()

    assert has_element?(view, "#setup-error", "License key ")
    assert has_element?(view, ~s(#setup-license-check[data-result="error"]))
    assert AlterneraProxy.Admin.setup_pending?()
    assert {:ok, nil} = Store.fetch_key()
    assert {:error, _} = sign_in("admin", @password)
  end

  test "a valid key switches the form to email sign-in before submit", %{conn: conn, priv: priv} do
    {:ok, view, _html} = live(conn, "/setup")
    assert has_element?(view, "#setup_form_username")

    view
    |> form("#setup-form", setup_form: %{license_key: LicenseFixtures.token(priv)})
    |> render_change()

    assert has_element?(view, ~s(#setup-license-check[data-result="ok"]), "Acme AB")
    assert has_element?(view, "#setup_form_email")
    refute has_element?(view, "#setup_form_username")

    # Verified, not stored: only the submit installs it.
    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.pro?()

    # Clearing the textarea drops back to the Free-mode form.
    view |> form("#setup-form", setup_form: %{license_key: ""}) |> render_change()
    assert has_element?(view, "#setup_form_username")
    refute has_element?(view, "#setup-license-check")
  end

  # A key change re-renders the form while the key has focus; LiveView
  # resets every other input to what the server rendered, so the fields the
  # user typed into are left alone.
  test "a key change leaves the typed email and passwords alone", %{conn: conn, priv: priv} do
    {:ok, view, _html} = live(conn, "/setup")

    view
    |> form("#setup-form", setup_form: %{license_key: LicenseFixtures.token(priv)})
    |> render_change()

    for field <- ["email", "password", "password_confirmation"] do
      assert has_element?(
               view,
               ~s(#setup-form-#{field}-field[phx-update="ignore"] #setup_form_#{field})
             )
    end
  end

  test "a subset key keeps the admin username", %{conn: conn, priv: priv} do
    {:ok, view, _html} = live(conn, "/setup")

    view
    |> form("#setup-form",
      setup_form: %{license_key: LicenseFixtures.token(priv, %{features: ["metrics"]})}
    )
    |> render_change()

    assert has_element?(view, ~s(#setup-license-check[data-result="ok"]), "metrics")
    assert has_element?(view, "#setup_form_username")
  end

  test "a valid key with a rejected password stores nothing", %{conn: conn, priv: priv} do
    key = LicenseFixtures.token(priv)
    {:ok, view, _html} = live(conn, "/setup")

    view
    |> form("#setup-form", setup_form: %{license_key: key})
    |> render_change()

    html =
      view
      |> form("#setup-form",
        setup_form: %{
          license_key: key,
          email: "operator@example.org",
          password: @password,
          password_confirmation: "does-not-match"
        }
      )
      |> render_submit()

    assert html =~ "setup-error"
    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.license()
  end

  test "a valid key licenses the install and claims by email", %{
    conn: conn,
    admin: admin,
    priv: priv
  } do
    key = LicenseFixtures.token(priv)
    {:ok, view, _html} = live(conn, "/setup")

    view
    |> form("#setup-form", setup_form: %{license_key: key})
    |> render_change()

    view
    |> form("#setup-form",
      setup_form: %{
        license_key: key,
        email: "operator@example.org",
        password: @password,
        password_confirmation: @password
      }
    )
    |> render_submit()

    flash = assert_redirect(view, "/sign-in")
    assert flash["info"] =~ "Licensed to Acme AB until 2030-01-01"
    assert flash["info"] =~ "Sign in with your email and this password"

    assert {:ok, ^key} = Store.fetch_key()
    assert Licensing.pro?()

    assert {:ok, %User{setup_pending: false} = signed_in} =
             sign_in("operator@example.org", @password)

    assert signed_in.id == admin.id
  end
end
