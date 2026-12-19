defmodule AlterneraWeb.SignInLiveTest do
  # The :pro flag is scoped to the test process tree, not the global app env.
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  @password "password123"

  describe "free mode" do
    setup do
      Alternera.Licensing.put_test_override(:pro, false)
      admin = create_user(%{is_super_admin: true})
      %{admin: admin}
    end

    test "renders a username form without email-based flows", %{conn: conn} do
      {:ok, view, html} = live(conn, "/sign-in")

      assert has_element?(view, "#free-mode-sign-in-form")
      assert has_element?(view, "input[name='user[email]'][type='text']")
      assert html =~ "Username"
      refute html =~ "Forgot your password?"
      assert html =~ "alternera.reset_admin_password"
    end

    # CVE-2026-81632: the sign-in token went to the exchange as ?token= in a
    # GET redirect, so browser history and request logs kept it.
    test "signs in with username admin and posts the token to the exchange", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/sign-in")

      view
      |> form("#free-mode-sign-in-form", user: %{email: "admin", password: @password})
      |> render_submit()

      token_form = form(view, "#free-mode-sign-in-with-token-form")
      assert has_element?(view, "#free-mode-sign-in-with-token-form[method='post']")

      refute has_element?(
               view,
               "#free-mode-sign-in-with-token-form input[name='token'][value='']"
             )

      conn = follow_trigger_action(token_form, conn)

      assert conn.method == "POST"
      assert conn.request_path =~ "sign_in_with_token"
      assert conn.query_string == ""
      assert redirected_to(conn) == "/monitor"
      assert get_session(conn, "user_token")
    end

    test "the token exchange no longer accepts the token in a GET query", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/sign-in")

      view
      |> form("#free-mode-sign-in-form", user: %{email: "admin", password: @password})
      |> render_submit()

      [token] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#free-mode-sign-in-with-token-form input[name='token']")
        |> LazyHTML.attribute("value")

      path = view |> element("#free-mode-sign-in-with-token-form") |> render() |> action_of()
      conn = get(conn, path <> "?token=" <> token)

      refute get_session(conn, "user_token")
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
      Alternera.Licensing.put_test_override(:pro, true)
      admin = create_user(%{is_super_admin: true})
      %{admin: admin}
    end

    test "asks for the address first, with a link or a password", %{conn: conn} do
      {:ok, view, html} = live(conn, "/sign-in")

      assert has_element?(view, "#sign-in-form input[name='user[email]'][type='email']")
      assert has_element?(view, "#sign-in-send-link", "Send me a link")
      assert has_element?(view, "#sign-in-use-password", "Use a password")
      refute has_element?(view, "#sign-in-password")
      refute html =~ "Forgot your password?"
      refute has_element?(view, "#free-mode-sign-in-form")

      # The password field shows under the address the user typed, with no
      # look-up: the page never tells who signs in with a password.
      view
      |> form("#sign-in-form", user: %{email: "someone@example.com"})
      |> render_submit(%{"way" => "password"})

      assert has_element?(view, "#sign-in-password")
      assert has_element?(view, "#sign-in-email[value='someone@example.com']")
      assert has_element?(view, "#sign-in-submit", "Sign in")
      assert has_element?(view, "#sign-in-send-link", "Send me a link instead")
      assert has_element?(view, "#sign-in-forgot", "Forgot your password?")
      refute has_element?(view, "#sign-in-error")
    end

    test "with email off the password shows at once and no reset is offered", %{conn: conn} do
      Alternera.SystemSettings.put_test_override(:email, %{enabled: false})

      {:ok, view, html} = live(conn, "/sign-in")

      assert has_element?(view, "#sign-in-email")
      assert has_element?(view, "#sign-in-password")
      refute has_element?(view, "#sign-in-send-link")
      refute has_element?(view, "#sign-in-use-password")
      refute html =~ "Forgot your password?"
      refute has_element?(view, "#free-mode-sign-in-form")
      refute html =~ "alternera.reset_admin_password"
    end

    test "a wrong password gets the same answer as an unknown address", %{
      conn: conn,
      admin: admin
    } do
      Alternera.SystemSettings.put_test_override(:email, %{enabled: false})
      {:ok, view, _html} = live(conn, "/sign-in")

      for email <- [to_string(admin.email), "nobody@example.com"] do
        view
        |> form("#sign-in-form", user: %{email: email, password: "wrong-password"})
        |> render_submit(%{"way" => "sign_in"})

        assert view |> element("#sign-in-error") |> render() =~
                 "Incorrect mail address or password"

        assert has_element?(view, "#sign-in-email[value='#{email}']")
      end
    end

    test "/reset goes back to sign-in, saying nothing, while email is off", %{conn: conn} do
      Alternera.SystemSettings.put_test_override(:email, %{enabled: false})

      assert {:error, {:live_redirect, %{to: "/sign-in"} = redirect}} = live(conn, "/reset")
      assert Map.get(redirect, :flash, %{}) in [%{}, nil]
    end

    test "/reset still opens the request form while email is on", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/reset")

      assert has_element?(view, "form#user-password-request-password-reset-token")
    end

    test "the password posts the sign-in token instead of redirecting with it", %{
      conn: conn,
      admin: admin
    } do
      Alternera.SystemSettings.put_test_override(:email, %{enabled: false})
      {:ok, view, _html} = live(conn, "/sign-in")

      view
      |> form("#sign-in-form", user: %{email: to_string(admin.email), password: @password})
      |> render_submit(%{"way" => "sign_in"})

      token_form = "#sign-in-with-token-form"
      assert has_element?(view, "#{token_form}[method='post']")

      conn = follow_trigger_action(form(view, token_form), conn)

      assert conn.query_string == ""
      assert redirected_to(conn) == "/monitor"
      assert get_session(conn, "user_token")
    end

    # The sign-in form is a LiveView, so the credentials never reach the
    # :sign_in phase: it hands the token exchange a :sign_in_with_token, and
    # AuthController used to record the timestamp only for :sign_in. Every
    # account therefore read "Last Sign In: Never" forever.
    test "the token exchange records the sign-in timestamp", %{conn: conn, admin: admin} do
      refute admin.last_signed_in_at

      {:ok, view, _html} = live(conn, "/sign-in")

      view
      |> form("#sign-in-form", user: %{email: to_string(admin.email)})
      |> render_submit(%{"way" => "password"})

      view
      |> form("#sign-in-form", user: %{email: to_string(admin.email), password: @password})
      |> render_submit(%{"way" => "sign_in"})

      follow_trigger_action(form(view, "#sign-in-with-token-form"), conn)

      reloaded =
        Ash.get!(Alternera.Accounts.User, admin.id,
          actor: Alternera.SystemActor.new(),
          authorize?: false
        )

      assert reloaded.last_signed_in_at
    end

    # AlterneraWeb.AuthResetForm exists only to give this form an id (the
    # library's own component omits it, so LiveView can't recover the form
    # after a reconnect). Assert the id and drive both of its events, so the
    # replacement can't silently rot against the library component.
    test "the password-reset request form has a DOM id and handles its events", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/reset")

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

  # Issue #72. The throttle is off in the test config; these switch it on for
  # their own process tree. Every LiveView test connects from 127.0.0.1, so
  # the address limit is set out of reach and the account limit (the admin
  # created per test) is what trips.
  describe "throttling" do
    @throttle [
      enabled: true,
      ip_max_failures: 1_000,
      account_free_failures: 2,
      account_base_delay_ms: 60_000
    ]

    setup do
      Alternera.ScopedEnv.put_test_override(:sign_in_throttle, @throttle)
      %{admin: create_user(%{is_super_admin: true})}
    end

    test "the Free page says so instead of calling the password wrong", %{conn: conn} do
      Alternera.Licensing.put_test_override(:pro, false)
      {:ok, view, _html} = live(conn, "/sign-in")

      submit = fn password ->
        view
        |> form("#free-mode-sign-in-form", user: %{email: "admin", password: password})
        |> render_submit()
      end

      for _ <- 1..2 do
        submit.("wrong-password")
        assert view |> element("#sign-in-error") |> render() =~ "Incorrect username or password"
      end

      submit.(@password)

      assert view |> element("#sign-in-error") |> render() =~ "Too many sign-in attempts"
      refute has_element?(view, "#free-mode-sign-in-with-token-form input[name='token'][value]")
    end

    test "the licensed page says so instead of calling the password wrong", %{
      conn: conn,
      admin: admin
    } do
      Alternera.Licensing.put_test_override(:pro, true)
      Alternera.SystemSettings.put_test_override(:email, %{enabled: false})
      {:ok, view, _html} = live(conn, "/sign-in")

      for password <- ["wrong-password", "wrong-password", @password] do
        view
        |> form("#sign-in-form", user: %{email: to_string(admin.email), password: password})
        |> render_submit(%{"way" => "sign_in"})
      end

      assert view |> element("#sign-in-error") |> render() =~ "Too many sign-in attempts"
      # The token input only gets a value once a sign-in succeeds.
      refute has_element?(view, "#sign-in-with-token-form input[name='token'][value]")
    end

    test "the form POST counts failures per client address", %{conn: conn, admin: admin} do
      Alternera.Licensing.put_test_override(:pro, true)

      Alternera.ScopedEnv.put_test_override(
        :sign_in_throttle,
        Keyword.merge(@throttle, ip_max_failures: 2, account_free_failures: 100)
      )

      n = System.unique_integer([:positive])
      ip = {10, 99, rem(div(n, 256), 256), rem(n, 256)}

      post_sign_in = fn email, password ->
        conn
        |> Plug.Test.put_peer_data(%{address: ip, port: 40_000, ssl_cert: nil})
        |> post("/auth/user/password/sign_in", %{
          "user" => %{"email" => email, "password" => password}
        })
      end

      # Two different accounts: only the address links the failures.
      for n <- 1..2 do
        conn = post_sign_in.("nobody#{n}@example.com", "wrong-password")
        assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Incorrect email or password"
      end

      conn = post_sign_in.(to_string(admin.email), @password)

      assert redirected_to(conn) == "/sign-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Too many sign-in attempts"
      refute get_session(conn, "user_token")
    end
  end

  defp action_of(html) do
    [action] =
      html |> LazyHTML.from_fragment() |> LazyHTML.query("form") |> LazyHTML.attribute("action")

    action
  end
end
