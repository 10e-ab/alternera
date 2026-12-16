defmodule AlterneraWeb.ConfirmChangeSignInTest do
  @moduledoc """
  An email change is confirmed only from the owner's own session, and
  confirming signs nobody in (F57). The link goes to the new, unproven
  address and needs only its token: whoever received a mistyped address was
  signed in as the account's owner with no password, and the change itself
  made the login email theirs (`Plugs.EmailChangeByOwner`).
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.User
  alias AshAuthentication.AddOn.Confirmation
  alias AshAuthentication.Info

  # The token the confirmation mail carries, for a change of `user`'s
  # address to `new_email`.
  defp confirmation_token(user, new_email) do
    strategy = Info.strategy!(User, :confirm_change)
    changeset = Ash.Changeset.for_update(user, :update, %{email: new_email})
    {:ok, token} = Confirmation.confirmation_token(strategy, changeset, user)
    token
  end

  defp confirm(conn, token), do: post(conn, "/auth/user/confirm_change", %{"confirm" => token})

  defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

  test "a browser with no session applies nothing and is sent to sign in", %{conn: conn} do
    user = create_user(%{})
    old_email = to_string(user.email)
    new_email = "moved-#{System.unique_integer([:positive])}@example.com"
    token = confirmation_token(user, new_email)

    conn = confirm(conn, token)

    assert redirected_to(conn) == "/sign-in"
    assert get_session(conn, :return_to) == "/confirm_change/" <> URI.encode_www_form(token)
    refute get_session(conn, "user_token")
    assert to_string(reload(user).email) == old_email
  end

  test "another user's session applies nothing", %{conn: conn} do
    user = create_user(%{})
    other = create_user(%{})
    old_email = to_string(user.email)
    new_email = "moved-#{System.unique_integer([:positive])}@example.com"

    conn = conn |> log_in_user(other) |> confirm(confirmation_token(user, new_email))

    assert redirected_to(conn) == "/sign-in"
    assert to_string(reload(user).email) == old_email
  end

  test "the owner's own session stays signed in and goes to Settings", %{conn: conn} do
    user = create_user(%{})
    new_email = "moved-#{System.unique_integer([:positive])}@example.com"

    conn = conn |> log_in_user(user) |> confirm(confirmation_token(user, new_email))

    assert redirected_to(conn) == "/settings"
    assert to_string(reload(user).email) == new_email
  end

  test "the confirm page's own form, which nests the token under user, works", %{conn: conn} do
    user = create_user(%{})
    new_email = "moved-#{System.unique_integer([:positive])}@example.com"
    token = confirmation_token(user, new_email)

    conn =
      conn
      |> log_in_user(user)
      |> post("/auth/user/confirm_change", %{"user" => %{"confirm" => token}})

    assert redirected_to(conn) == "/settings"
    assert to_string(reload(user).email) == new_email
  end
end
