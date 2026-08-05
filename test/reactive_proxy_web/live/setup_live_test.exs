defmodule ReactiveProxyWeb.SetupLiveTest do
  # async: false — the Free-mode tests toggle the global :pro flag.
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.User

  setup do
    original = Application.get_env(:reactive_proxy, :pro)
    on_exit(fn -> Application.put_env(:reactive_proxy, :pro, original) end)
    :ok
  end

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

  test "PRO setup claims the install with a chosen email and password", %{conn: conn} do
    admin = create_pending_admin()

    {:ok, view, html} = live(conn, "/setup")
    assert html =~ "First-run setup"

    # The login email is editable in PRO, prefilled with the seeded placeholder.
    assert has_element?(view, "#setup_form_email[value='#{admin.email}']")
    refute has_element?(view, "#setup_form_username")

    view
    |> form("#setup-form",
      setup_form: %{
        email: "operator@example.org",
        password: "brand-new-password",
        password_confirmation: "brand-new-password"
      }
    )
    |> render_submit()

    {path, _flash} = assert_redirect(view)
    assert path == "/sign-in"

    # The chosen email is the login now; the window is closed.
    assert {:ok, %User{setup_pending: false, must_change_password: false} = signed_in} =
             sign_in("operator@example.org", "brand-new-password")

    assert signed_in.id == admin.id

    # A second visit cannot claim again.
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, "/setup")
  end

  test "Free-mode setup shows the fixed admin username", %{conn: conn} do
    Application.put_env(:reactive_proxy, :pro, false)
    admin = create_pending_admin()

    {:ok, view, _html} = live(conn, "/setup")

    assert has_element?(view, "#setup_form_username[value='admin'][readonly]")
    refute has_element?(view, "#setup_form_email")

    view
    |> form("#setup-form",
      setup_form: %{password: "brand-new-password", password_confirmation: "brand-new-password"}
    )
    |> render_submit()

    assert_redirect(view, "/sign-in")

    assert {:ok, %User{} = signed_in} = sign_in("admin", "brand-new-password")
    assert signed_in.id == admin.id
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

  test "a racing second claim with a stale struct cannot overwrite the winner" do
    pending_admin = create_pending_admin()

    claim = fn password ->
      pending_admin
      |> Ash.Changeset.for_update(
        :claim_initial_setup,
        %{password: password, password_confirmation: password},
        authorize?: false
      )
      |> Ash.update()
    end

    assert {:ok, _} = claim.("winner-password-1")

    # The second call uses the SAME stale struct (setup_pending still true in
    # memory), so the validation passes — the conditional UPDATE must reject.
    assert {:error, _} = claim.("attacker-password-1")

    assert {:ok, %User{}} = sign_in(to_string(pending_admin.email), "winner-password-1")
    assert {:error, _} = sign_in(to_string(pending_admin.email), "attacker-password-1")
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
