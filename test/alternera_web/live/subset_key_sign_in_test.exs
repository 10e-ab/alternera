defmodule AlterneraWeb.SubsetKeySignInTest do
  @moduledoc """
  Email sign-in used to require a full licence, so a subset key granting
  multi_user let the Users tab create accounts that could never sign in: the
  sign-in page kept its single `admin` username. Sign-in, the setup page and
  password resets now follow the multi_user feature itself.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  @password "password123"

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    Alternera.Licensing.put_test_override(:pro, false)
    %{user: user}
  end

  test "multi_user without a full licence gives the email form and signs the user in", %{
    conn: conn,
    user: user
  } do
    Alternera.Licensing.put_test_override(:features, %{multi_user: true})

    {:ok, view, _html} = live(conn, "/sign-in")

    refute has_element?(view, "#free-mode-sign-in-form")
    assert has_element?(view, "input[name='user[email]'][type='email']")
    assert has_element?(view, "#sign-in-use-password")

    view
    |> form("#sign-in-form", user: %{email: to_string(user.email)})
    |> render_submit(%{"way" => "password"})

    assert has_element?(view, "#sign-in-forgot", "Forgot your password?")

    view
    |> form("#sign-in-form", user: %{email: to_string(user.email), password: @password})
    |> render_submit(%{"way" => "sign_in"})

    conn =
      view
      |> form("#sign-in-with-token-form")
      |> follow_trigger_action(conn)

    assert conn.request_path =~ "sign_in_with_token"
    assert get_session(conn, "user_token")
  end

  test "without multi_user the free-mode form stays", %{conn: conn} do
    Alternera.Licensing.put_test_override(:features, %{multi_user: false})

    {:ok, view, _html} = live(conn, "/sign-in")

    assert has_element?(view, "#free-mode-sign-in-form")
  end
end
