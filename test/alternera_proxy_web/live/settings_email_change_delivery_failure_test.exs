defmodule AlterneraProxyWeb.SettingsEmailChangeDeliveryFailureTest do
  @moduledoc """
  With email enabled, `:change_email` mails a confirmation link from inside
  the action's transaction, and `Email.deliver!/2` raises when the mail
  cannot be sent. The Security tab must turn that into an error toast and
  leave the address unchanged, not let the exception take the Settings
  LiveView down.

  Also: each card's notices share a toast id, so a new error replaces the
  last one instead of standing beside it.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemSettings
  alias AlterneraProxyWeb.Settings.SecurityTab

  @password "password123"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "delivery-#{System.unique_integer([:positive])}@test.com",
        password: @password,
        current_tenant_id: tenant.id
      })

    global = Application.get_env(:alternera_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :multi_user, true))

    {:ok, conn: log_in_user(conn, user), user: user}
  end

  defp stored_email(user) do
    User |> Ash.get!(user.id, authorize?: false) |> Map.fetch!(:email) |> to_string()
  end

  test "a confirmation that cannot be sent shows an error and keeps the address",
       %{conn: conn, user: user} do
    # Password auth with a username and no stored password: Email.deliver/1
    # refuses with :smtp_password_missing before reaching any relay, so the
    # sender's deliver!/2 raises just as it does for an unreachable relay.
    SystemSettings.put_test_override(:email, %{
      enabled: true,
      relay: "smtp.example.com",
      auth: :password,
      username: "mailer",
      password: nil,
      sender_name: "Alternera Proxy",
      sender_address: "noreply@example.com"
    })

    # The suite runs with Logger at :none; let this module's error through so
    # the test can see it is logged (as test_helper.exs does for another).
    Logger.put_module_level(SecurityTab, :error)
    on_exit(fn -> Logger.delete_module_level(SecurityTab) end)

    {:ok, view, _html} = live(conn, "/settings?settings_tab=password")

    log =
      capture_log(fn ->
        view
        |> with_target("#security-tab")
        |> render_submit("change_email", %{
          "email_form" => %{"email" => "moved@test.com", "current_password" => @password}
        })
      end)

    assert Process.alive?(view.pid)
    assert log =~ "Could not send the email-change confirmation for user #{user.id}"

    assert_push_event(view, "notification", %{
      type: "error",
      message: "Could not send the confirmation email" <> _
    })

    assert stored_email(user) == to_string(user.email)
  end

  test "the password card's notices replace each other rather than stack", %{conn: conn} do
    # A toast lingers for a few seconds; without a shared id, a quick
    # resubmit with a mismatched confirmation showed the earlier "Current
    # password is incorrect" beside the new error as if both were true.
    {:ok, view, _html} = live(conn, "/settings?settings_tab=password")

    submit = fn current, confirmation ->
      view
      |> with_target("#security-tab")
      |> render_submit("change_password", %{
        "password_form" => %{
          "current_password" => current,
          "password" => "newpass12345",
          "password_confirmation" => confirmation
        }
      })
    end

    submit.("wrongwrong1", "newpass12345")

    assert_push_event(view, "notification", %{
      type: "error",
      message: "Current password is incorrect",
      id: id
    })

    submit.(@password, "different999")

    assert_push_event(view, "notification", %{type: "error", message: message, id: ^id})
    assert message =~ "confirmation"
  end
end
