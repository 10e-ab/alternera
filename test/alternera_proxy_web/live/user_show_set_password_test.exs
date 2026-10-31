defmodule AlterneraProxyWeb.UserShowSetPasswordTest do
  @moduledoc """
  Set Password on a user's admin page (`:admin_set_password`): a super admin
  sets ANOTHER user's password, which forces a change at the next sign-in.
  With email off it is the only recovery for a forgotten password, so it is
  offered whatever the email setting.

  The button is a convenience, not the guard: the `set_password` event
  re-checks super admin + the multi_user licensing gate + "not yourself", and
  the action checks them a third time. The typed password must never come
  back in the rendered page.

  The licensing and email overrides are process-scoped, so `async: true`.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemSettings

  @button "#set-password-button"
  @modal "#set-password-modal"
  @form "#set-password-form"
  @old_password "password123"
  @new_password "brand-new-pass-789"

  setup %{conn: conn} do
    Licensing.put_test_override(:pro, true)
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    other = create_user(%{current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin), admin: admin, other: other, home: home}
  end

  defp sign_in(user, password) do
    User
    |> Ash.Query.for_read(
      :sign_in_with_password,
      %{email: to_string(user.email), password: password},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read_one(authorize?: false)
  end

  defp open_modal(view) do
    view |> element(@button) |> render_click()
    assert has_element?(view, @modal)
    view
  end

  defp submit(view, password, confirmation) do
    view
    |> form(@form, set_password: %{password: password, password_confirmation: confirmation})
    |> render_submit()
  end

  describe "the button" do
    test "is offered to a super admin on another user's page, email on or off",
         %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      assert has_element?(view, @button)

      SystemSettings.put_test_override(:email, %{enabled: false})
      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      assert has_element?(view, @button)
    end

    test "is absent on your own page", %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, "/users/#{admin.id}")
      refute has_element?(view, @button)
    end

    test "is absent without the multi_user gate", %{conn: conn, other: other} do
      Licensing.put_test_override(:features, %{super_admin_bypass: true, multi_user: false})

      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      refute has_element?(view, @button)
    end

    test "a viewer who is not a super admin never reaches the page",
         %{conn: conn, home: home, other: other} do
      peer = create_user(%{current_tenant_id: home.id})
      conn = conn |> recycle() |> log_in_user(peer)

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, "/users/#{other.id}")
    end
  end

  describe "setting a password" do
    test "the modal has write-only inputs and says what happens", %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      open_modal(view)

      for input <- ["#set-password-password", "#set-password-password-confirmation"] do
        assert has_element?(view, "#{input}[type='password'][autocomplete='new-password']")
        assert has_element?(view, "#{input}[value='']")
      end

      assert has_element?(view, "#set-password-note", "next sign-in")
      assert has_element?(view, "#set-password-note", "signed out everywhere")

      view |> element("button[phx-click='hide_set_password_modal']", "Cancel") |> render_click()
      refute has_element?(view, @modal)
    end

    test "sets the password, forces a change at next sign-in and closes the modal",
         %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      refute has_element?(view, "#must-change-password-badge")

      html = view |> open_modal() |> submit(@new_password, @new_password)

      refute html =~ @new_password
      refute has_element?(view, @modal)

      assert_push_event(view, "notification", %{type: "success", message: message})

      assert message ==
               "Password set for #{other.email}. They must choose a new one at next sign-in."

      # The page was reloaded, not just told.
      assert has_element?(view, "#must-change-password-badge")

      assert {:ok, %User{must_change_password: true}} = sign_in(other, @new_password)
      assert {:error, _} = sign_in(other, @old_password)
    end

    test "a mismatch is shown on the confirmation and echoes nothing", %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, "/users/#{other.id}")

      html = view |> open_modal() |> submit(@new_password, "a-different-pass-000")

      assert has_element?(view, @modal)
      assert has_element?(view, "#set-password-password-confirmation.alternera-input-error")
      refute has_element?(view, "#set-password-password.alternera-input-error")
      refute html =~ @new_password
      refute html =~ "a-different-pass-000"
      assert has_element?(view, "#set-password-password[value='']")

      assert {:ok, %User{}} = sign_in(other, @old_password)
    end

    test "a short password is shown on the password and echoes nothing",
         %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, "/users/#{other.id}")

      html = view |> open_modal() |> submit("sh0rt-x", "sh0rt-x")

      assert has_element?(view, @modal)
      assert has_element?(view, "#set-password-password.alternera-input-error")
      assert has_element?(view, "#{@form} p", "8")
      refute html =~ "sh0rt-x"

      assert {:ok, %User{}} = sign_in(other, @old_password)
    end
  end

  describe "a hand-made set_password event" do
    defp crafted(view) do
      render_hook(view, "set_password", %{
        "set_password" => %{"password" => @new_password, "password_confirmation" => @new_password}
      })
    end

    test "is refused on your own page", %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, "/users/#{admin.id}")

      html = crafted(view)

      refute html =~ @new_password
      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "Settings → Security"

      assert {:ok, %User{must_change_password: false}} = sign_in(admin, @old_password)
    end

    test "is refused without the multi_user gate", %{conn: conn, other: other} do
      Licensing.put_test_override(:features, %{super_admin_bypass: true, multi_user: false})
      {:ok, view, _html} = live(conn, "/users/#{other.id}")

      crafted(view)
      render_hook(view, "show_set_password_modal", %{})

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "permission"
      refute has_element?(view, @modal)

      assert {:ok, reloaded} = Ash.get(User, other.id, authorize?: false)
      refute reloaded.must_change_password
    end
  end
end
