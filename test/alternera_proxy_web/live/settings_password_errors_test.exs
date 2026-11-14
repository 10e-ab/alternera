defmodule AlterneraProxyWeb.SettingsPasswordErrorsTest do
  @moduledoc """
  F36: Settings → Password with a wrong current password AND a confirmation
  that does not match answered "Failed to change password. Please try
  again." (the wrong password came in a Forbidden alongside the mismatch,
  and only a lone `AuthenticationFailed` was matched), and the catch-all
  logged `inspect(error)`, which held the typed confirmation.
  """
  # async: false — the log line is the point, and the Logger level it raises is global.
  use AlterneraProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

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
end
