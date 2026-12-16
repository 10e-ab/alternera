defmodule AlterneraWeb.UserDestroyEndsSessionsTest do
  @moduledoc """
  Deleting a user ends their connected LiveViews (F54). A mounted LiveView
  never re-runs the session lookup, so before `LogOutEverywhereOnDestroy` a
  deleted user's open page kept its `current_user` struct, super-admin flag
  included, and its live subscriptions, until the socket reconnected.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.User

  test "a deleted user's open page is sent to the sign-in page", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    {:ok, view, _html} = live(log_in_user(conn, user), "/monitor?monitor_tab=http")

    Ash.destroy!(user, authorize?: false)

    assert_redirect(view, "/sign-in")
  end

  test "a delete that fails leaves the user's pages alone", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    {:ok, view, _html} = live(log_in_user(conn, user), "/monitor?monitor_tab=http")

    # A hook that fails after the delete rolls it back, and with it the
    # broadcast, which waits for the commit.
    assert {:error, _error} =
             user
             |> Ash.Changeset.for_destroy(:destroy)
             |> Ash.Changeset.after_action(fn _changeset, _user -> {:error, "refused"} end)
             |> Ash.destroy(authorize?: false)

    assert Ash.get!(User, user.id, authorize?: false)
    refute_redirected(view, "/sign-in")
  end
end
