defmodule ReactiveProxyWeb.SignInLiveTest do
  # async: false — toggles the global :pro flag.
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  @password "password123"

  setup do
    original = Application.get_env(:reactive_proxy, :pro)
    on_exit(fn -> Application.put_env(:reactive_proxy, :pro, original) end)
    :ok
  end

  describe "free mode" do
    setup do
      Application.put_env(:reactive_proxy, :pro, false)
      admin = create_user(%{is_super_admin: true})
      %{admin: admin}
    end

    test "renders a username form without email-based flows", %{conn: conn} do
      {:ok, view, html} = live(conn, "/sign-in")

      assert has_element?(view, "#free-mode-sign-in-form")
      assert has_element?(view, "input[name='user[email]'][type='text']")
      assert html =~ "Username"
      refute html =~ "Forgot your password?"
      assert html =~ "reactive_proxy.reset_admin_password"
    end

    test "signs in with username admin and redirects to the token exchange", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/sign-in")

      view
      |> form("#free-mode-sign-in-form", user: %{email: "admin", password: @password})
      |> render_submit()

      {path, _flash} = assert_redirect(view)
      assert path =~ "sign_in_with_token"
      assert path =~ "token="
    end

    test "shows a generic error for wrong credentials", %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, "/sign-in")

      html =
        view
        |> form("#free-mode-sign-in-form", user: %{email: "admin", password: "wrong-password"})
        |> render_submit()

      assert has_element?(view, "#sign-in-error")
      # The username is kept as typed; the super admin's real email (which
      # the sign-in preparation maps "admin" to) must never leak into the page.
      assert has_element?(view, "input[name='user[email]'][value='admin']")
      refute html =~ to_string(admin.email)
    end

    test "survives a hand-crafted non-string email payload", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/sign-in")

      view
      |> element("#free-mode-sign-in-form")
      |> render_submit(%{user: %{email: %{"x" => "1"}, password: "whatever"}})

      assert has_element?(view, "#sign-in-error")
      assert has_element?(view, "input[name='user[email]']")
    end

    test "shows the same generic error when the email is used as login", %{
      conn: conn,
      admin: admin
    } do
      {:ok, view, _html} = live(conn, "/sign-in")

      view
      |> form("#free-mode-sign-in-form",
        user: %{email: to_string(admin.email), password: @password}
      )
      |> render_submit()

      assert has_element?(view, "#sign-in-error")
    end
  end

  describe "pro mode" do
    setup do
      Application.put_env(:reactive_proxy, :pro, true)
      admin = create_user(%{is_super_admin: true})
      %{admin: admin}
    end

    test "renders the stock email sign-in with the reset link", %{conn: conn} do
      {:ok, view, html} = live(conn, "/sign-in")

      assert has_element?(view, "input[name='user[email]'][type='email']")
      assert html =~ "Forgot your password?"
      refute has_element?(view, "#free-mode-sign-in-form")
    end

    # ReactiveProxyWeb.AuthResetForm exists only to give this form an id (the
    # library's own component omits it, so LiveView can't recover the form
    # after a reconnect). Assert the id and drive both of its events, so the
    # replacement can't silently rot against the library component.
    test "the password-reset request form has a DOM id and handles its events", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/sign-in")

      reset_form = "form#user-password-request-password-reset-token"
      assert has_element?(view, reset_form)

      assert view
             |> form(reset_form, user: %{email: "nobody@example.com"})
             |> render_change() =~ "nobody@example.com"

      view
      |> form(reset_form, user: %{email: "nobody@example.com"})
      |> render_submit()

      assert render(view) =~ "Forgot your password?"
    end
  end
end
