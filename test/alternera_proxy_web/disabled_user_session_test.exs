defmodule AlterneraProxyWeb.DisabledUserSessionTest do
  @moduledoc """
  End-to-end: disabling a user ends their existing web session on the next
  request (get_by_subject filters disabled users, and update_admin_status
  revokes their stored tokens).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AshAuthentication.Plug.Helpers, as: AuthPlugHelpers

  @password "password123"

  test "an existing session dies on the next request after the user is disabled", %{conn: conn} do
    user = create_user(%{})

    {:ok, signed_in} =
      User
      |> Ash.Query.for_read(
        :sign_in_with_password,
        %{email: to_string(user.email), password: @password},
        context: %{private: %{ash_authentication?: true}}
      )
      |> Ash.read_one(authorize?: false)

    conn =
      conn
      |> init_test_session(%{})
      |> AuthPlugHelpers.store_in_session(signed_in)

    # Session works before the disable: whatever /monitor does for this user,
    # it does not bounce them to the sign-in page. Any other status would
    # mean the session never worked, making the post-disable assertion moot.
    resp = get(conn, "/monitor")

    case resp.status do
      200 -> :ok
      302 -> refute redirected_to(resp) == "/sign-in"
      other -> flunk("expected a working session before disable, got status #{other}")
    end

    Ash.update!(user, %{disabled: true}, action: :update_admin_status, authorize?: false)

    resp = get(conn, "/monitor")
    assert redirected_to(resp) == "/sign-in"
  end

  test "a connected LiveView is force-redirected the moment the user is disabled", %{conn: conn} do
    user = create_user(%{})

    {:ok, signed_in} =
      User
      |> Ash.Query.for_read(
        :sign_in_with_password,
        %{email: to_string(user.email), password: @password},
        context: %{private: %{ash_authentication?: true}}
      )
      |> Ash.read_one(authorize?: false)

    conn =
      conn
      |> init_test_session(%{})
      |> AuthPlugHelpers.store_in_session(signed_in)

    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    Ash.update!(user, %{disabled: true}, action: :update_admin_status, authorize?: false)

    # The disable broadcast reaches the mounted LiveView and kills it without
    # waiting for a socket reconnect.
    assert_redirect(view, "/sign-in")
  end

  test "a connected LiveView is force-redirected when the password changes", %{conn: conn} do
    user = create_user(%{})

    {:ok, signed_in} =
      User
      |> Ash.Query.for_read(
        :sign_in_with_password,
        %{email: to_string(user.email), password: @password},
        context: %{private: %{ash_authentication?: true}}
      )
      |> Ash.read_one(authorize?: false)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AuthPlugHelpers.store_in_session(signed_in)

    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    # e.g. a console reset, or the owner rotating a compromised password in
    # another tab — token revocation alone would leave this socket working.
    {:ok, user_with_password} = Ash.get(User, user.id, authorize?: false)

    Ash.update!(
      user_with_password,
      %{
        current_password: @password,
        password: "rotated-password-1",
        password_confirmation: "rotated-password-1"
      },
      action: :change_password,
      actor: user,
      authorize?: false
    )

    assert_redirect(view, "/sign-in")
  end
end
