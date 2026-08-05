defmodule ReactiveProxyWeb.DisabledUserSessionTest do
  @moduledoc """
  End-to-end: disabling a user ends their existing web session on the next
  request (get_by_subject filters disabled users, and update_admin_status
  revokes their stored tokens).
  """
  use ReactiveProxyWeb.ConnCase, async: true

  import ReactiveProxy.TestHelpers

  alias AshAuthentication.Plug.Helpers, as: AuthPlugHelpers
  alias ReactiveProxy.Accounts.User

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
    # it does not bounce them to the sign-in page.
    resp = get(conn, "/monitor")

    if resp.status == 302 do
      refute redirected_to(resp) == "/sign-in"
    end

    Ash.update!(user, %{disabled: true}, action: :update_admin_status, authorize?: false)

    resp = get(conn, "/monitor")
    assert redirected_to(resp) == "/sign-in"
  end
end
