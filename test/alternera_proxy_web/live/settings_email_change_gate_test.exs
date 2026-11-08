defmodule AlterneraProxyWeb.SettingsEmailChangeGateTest do
  @moduledoc """
  Changing your own email address is gated on `:multi_user`: the Free tier
  signs its single admin in by username. Without the gate the Security tab
  has no email card, a hand-sent `change_email` event is refused, and the
  `:change_email` action itself is forbidden.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Licensing

  @password "password123"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "gate-#{System.unique_integer([:positive])}@test.com",
        password: @password,
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), user: user}
  end

  # Scoped to this test process and the LiveView it spawns.
  defp put_multi_user(enabled) do
    global = Application.get_env(:alternera_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :multi_user, enabled))
  end

  defp stored_email(user) do
    User |> Ash.get!(user.id, authorize?: false) |> Map.fetch!(:email) |> to_string()
  end

  test "licensed, Settings has an Email address page", %{conn: conn} do
    put_multi_user(true)

    {:ok, view, _html} = live(conn, "/settings?settings_tab=email")

    assert has_element?(view, "#change-email-form")
  end

  describe "without :multi_user" do
    setup do
      put_multi_user(false)
      :ok
    end

    test "Settings has no Email address page", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/settings?settings_tab=password")

      assert has_element?(view, "#security-tab")
      refute has_element?(view, "#settings-nav-email")
      refute has_element?(view, "#change-email-form")

      assert {:error, {:live_redirect, %{to: "/settings?settings_tab=preferences"}}} =
               live(conn, "/settings?settings_tab=email")
    end

    test "a hand-sent change_email event is refused", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/settings?settings_tab=password")

      view
      |> with_target("#security-tab")
      |> render_submit("change_email", %{
        "email_form" => %{"email" => "moved@test.com", "current_password" => @password}
      })

      assert stored_email(user) == user.email |> to_string()
    end

    test "the :change_email action is forbidden", %{user: user} do
      user = Ash.get!(User, user.id, authorize?: false)

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.update(user, %{email: "moved@test.com", current_password: @password},
                 action: :change_email,
                 actor: user
               )

      assert stored_email(user) == user.email |> to_string()
    end
  end
end
