defmodule AlterneraWeb.ChangePasswordLiveTest do
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.User
  alias Alternera.ScopedEnv
  alias AshAuthentication.Plug.Helpers, as: AuthPlugHelpers

  @password "password123"

  defp log_in(conn, user) do
    {:ok, signed_in} =
      User
      |> Ash.Query.for_read(
        :sign_in_with_password,
        %{email: to_string(user.email), password: @password},
        context: %{private: %{ash_authentication?: true}}
      )
      |> Ash.read_one(authorize?: false)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AuthPlugHelpers.store_in_session(signed_in)
  end

  describe "must_change_password gate" do
    setup %{conn: conn} do
      user = create_user(%{})
      conn = log_in(conn, user)
      user = Ash.Seed.update!(user, %{must_change_password: true})
      %{conn: conn, user: user}
    end

    test "dead render of other pages redirects to the change page", %{conn: conn} do
      resp = get(conn, "/monitor")
      assert redirected_to(resp) == "/change-password"
    end

    test "the browser_authenticated pipeline is gated too", %{conn: conn} do
      resp = post(conn, "/switch-tenant/#{Ecto.UUID.generate()}")
      assert redirected_to(resp) == "/change-password"
    end

    test "live mount of other pages redirects to the change page", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/change-password"}}} = live(conn, "/monitor")
    end

    test "changing the password clears the gate and signs out", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/change-password")
      html = render_async(view, 5_000)
      assert html =~ "set your own to continue"

      view
      |> form("#change-password-form",
        password_form: %{
          current_password: @password,
          password: "fresh-password-1",
          password_confirmation: "fresh-password-1"
        }
      )
      |> render_submit()

      {path, _flash} = assert_redirect(view)
      assert path == "/sign-in"

      assert {:ok, %User{must_change_password: false}} =
               User
               |> Ash.Query.for_read(
                 :sign_in_with_password,
                 %{email: to_string(user.email), password: "fresh-password-1"},
                 context: %{private: %{ash_authentication?: true}}
               )
               |> Ash.read_one(authorize?: false)
    end

    test "a wrong current password shows an error and keeps the gate", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/change-password")
      render_async(view, 5_000)

      view
      |> form("#change-password-form",
        password_form: %{
          current_password: "wrong-password",
          password: "fresh-password-1",
          password_confirmation: "fresh-password-1"
        }
      )
      |> render_submit()

      assert has_element?(view, "#change-password-error")
    end
  end

  test "says when wrong passwords must wait", %{conn: conn} do
    ScopedEnv.put_test_override(:sign_in_throttle, enabled: true)
    {:ok, view, _html} = live(log_in(conn, create_user(%{})), "/change-password")
    render_async(view, 5_000)

    for _attempt <- 1..6 do
      view
      |> form("#change-password-form",
        password_form: %{
          current_password: "wrong-password",
          password: "fresh-password-1",
          password_confirmation: "fresh-password-1"
        }
      )
      |> render_submit()
    end

    assert has_element?(view, "#change-password-error", "Too many wrong passwords")
  end

  test "works as a voluntary change page without the gate", %{conn: conn} do
    user = create_user(%{})
    conn = log_in(conn, user)

    {:ok, view, _html} = live(conn, "/change-password")
    html = render_async(view, 5_000)
    refute html =~ "set your own to continue"
  end

  test "requires a signed-in user", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, "/change-password")
  end
end
