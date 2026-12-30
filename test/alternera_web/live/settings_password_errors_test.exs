defmodule AlterneraWeb.SettingsPasswordErrorsTest do
  @moduledoc """
  F36: Settings → Password with a wrong current password AND a confirmation
  that does not match answered "Failed to change password. Please try
  again." (the wrong password came in a Forbidden alongside the mismatch,
  and only a lone `AuthenticationFailed` was matched), and the catch-all
  logged `inspect(error)`, which held the typed confirmation.
  """
  # async: false — the log line is the point, and the Logger level it raises is global.
  use AlterneraWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  setup do
    previous = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous) end)
  end

  test "a wrong current password is named, and no typed value is logged", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=password")

    log =
      capture_log(fn ->
        view
        |> form("form[phx-submit='change_password']", %{
          "password_form" => %{
            "current_password" => "not-the-password-1",
            "password" => "typed-new-secret-1",
            "password_confirmation" => "typed-other-secret-2"
          }
        })
        |> render_submit()

        assert_push_event(view, "notification", %{
          type: "error",
          message: "Current password is incorrect"
        })
      end)

    assert log =~ "Failed password change attempt"
    refute log =~ "typed-new-secret-1"
    refute log =~ "typed-other-secret-2"
    refute log =~ "not-the-password-1"
  end

  test "password and email say when wrong passwords must wait", %{conn: conn} do
    Alternera.ScopedEnv.put_test_override(:sign_in_throttle,
      enabled: true,
      account_free_failures: 1,
      account_base_delay_ms: 60_000
    )

    Alternera.SystemSettings.put_test_override(:email, %{
      enabled: true,
      relay: "smtp.example.com",
      sender_address: "proxy@example.com"
    })

    tenant = create_tenant()
    conn = log_in_user(conn, create_user(%{current_tenant_id: tenant.id}))

    capture_log(fn ->
      {:ok, view, _html} = live(conn, "/settings?settings_tab=password")

      wrong = %{
        "current_password" => "not-the-password-1",
        "password" => "typed-new-secret-1",
        "password_confirmation" => "typed-new-secret-1"
      }

      for _attempt <- 1..2 do
        view
        |> form("form[phx-submit='change_password']", %{"password_form" => wrong})
        |> render_submit()
      end

      assert_push_event(view, "notification", %{message: "Too many wrong passwords" <> _})

      {:ok, view, _html} = live(conn, "/settings?settings_tab=email")

      view
      |> form("#change-email-form", %{
        "email_form" => %{"email" => "next@example.com", "current_password" => "password123"}
      })
      |> render_submit()

      assert_push_event(view, "notification", %{message: "Too many wrong passwords" <> _})
    end)
  end
end
