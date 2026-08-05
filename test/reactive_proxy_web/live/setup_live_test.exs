defmodule ReactiveProxyWeb.SetupLiveTest do
  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.User

  defp create_pending_admin do
    user = create_user(%{is_super_admin: true})
    Ash.Seed.update!(user, %{setup_pending: true})
  end

  defp sign_in(identity, password) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read_one(authorize?: false)
  end

  test "sign-in redirects to setup while the install is unclaimed", %{conn: conn} do
    create_pending_admin()

    assert {:error, {:redirect, %{to: "/setup"}}} = live(conn, "/sign-in")
  end

  test "claims the install by setting a password, one shot", %{conn: conn} do
    admin = create_pending_admin()

    {:ok, view, html} = live(conn, "/setup")
    assert html =~ "First-run setup"

    # The sign-in username is shown explicitly (the admin email in PRO mode,
    # the literal "admin" in Free mode).
    assert has_element?(view, "#setup_form_username[value='#{admin.email}'][readonly]")

    view
    |> form("#setup-form",
      setup_form: %{password: "brand-new-password", password_confirmation: "brand-new-password"}
    )
    |> render_submit()

    {path, _flash} = assert_redirect(view)
    assert path == "/sign-in"

    # The password works, the window is closed, no forced change pending.
    assert {:ok, %User{setup_pending: false, must_change_password: false} = signed_in} =
             sign_in(to_string(admin.email), "brand-new-password")

    assert signed_in.id == admin.id

    # A second visit cannot claim again.
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, "/setup")
  end

  test "shows validation errors without claiming", %{conn: conn} do
    _admin = create_pending_admin()

    {:ok, view, _html} = live(conn, "/setup")

    view
    |> form("#setup-form",
      setup_form: %{password: "brand-new-password", password_confirmation: "different"}
    )
    |> render_submit()

    assert has_element?(view, "#setup-error")
    assert ReactiveProxy.Admin.setup_pending?()
  end

  test "redirects to sign-in when the install is already claimed", %{conn: conn} do
    _admin = create_user(%{is_super_admin: true})

    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, "/setup")
  end

  test "claim_initial_setup refuses a second claim at the action level" do
    admin = create_user(%{is_super_admin: true})
    refute admin.setup_pending

    assert {:error, error} =
             admin
             |> Ash.Changeset.for_update(
               :claim_initial_setup,
               %{password: "another-password1", password_confirmation: "another-password1"},
               authorize?: false
             )
             |> Ash.update()

    assert inspect(error) =~ "already set up"
  end
end
