defmodule Alternera.Accounts.RevokeLinksOnEmailChangeTest do
  @moduledoc """
  A link mailed to an address stops working once the account has another
  (`Changes.RevokeLinksOnEmailChange`): whoever reads the old mailbox could
  otherwise still reset the password or sign in. Sessions stay.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.User
  alias AshAuthentication.AddOn.Confirmation
  alias AshAuthentication.Info
  alias AshAuthentication.Jwt
  alias AshAuthentication.Strategy.MagicLink
  alias AshAuthentication.Strategy.Password

  setup do
    user = create_user()
    {:ok, reset} = Password.reset_token_for(Info.strategy!(User, :password), user)
    {:ok, link} = MagicLink.request_token_for(Info.strategy!(User, :magic_link), user)

    strategy = Info.strategy!(User, :confirm_new_user)

    {:ok, confirm} =
      Confirmation.confirmation_token(
        strategy,
        Ash.Changeset.for_update(user, :update, %{email: to_string(user.email)}),
        user
      )

    {:ok, session, _claims} = Jwt.token_for_user(user, %{}, [])
    %{user: user, links: [reset: reset, link: link, confirm: confirm], session: session}
  end

  defp alive?(token), do: match?({:ok, _claims, _resource}, Jwt.verify(token, User))
  defp new_address, do: "moved#{System.unique_integer([:positive])}@test.com"

  test "an administrator's new address stops the links and keeps the session", ctx do
    for {name, token} <- ctx.links, do: assert(alive?(token), "#{name} before")

    Ash.update!(ctx.user, %{email: new_address()}, action: :update, authorize?: false)

    for {name, token} <- ctx.links, do: refute(alive?(token), "#{name} after")
    assert alive?(ctx.session)
  end

  test "so does a change the user confirms", ctx do
    strategy = Info.strategy!(User, :confirm_change)
    changeset = Ash.Changeset.for_update(ctx.user, :update, %{email: new_address()})
    {:ok, token} = Confirmation.confirmation_token(strategy, changeset, ctx.user)

    assert {:ok, _user} = Confirmation.Actions.confirm(strategy, %{"confirm" => token}, [])

    for {name, token} <- ctx.links, do: refute(alive?(token), "#{name} after")
    assert alive?(ctx.session)
  end

  test "a change of the name alone stops nothing", ctx do
    Ash.update!(ctx.user, %{name: "Sam Cole"}, action: :update, authorize?: false)
    for {name, token} <- ctx.links, do: assert(alive?(token), "#{name} after")
  end

  test "asking for a change stops nothing until it is confirmed", ctx do
    Ash.update!(ctx.user, %{email: new_address(), current_password: "password123"},
      action: :change_email,
      actor: ctx.user
    )

    for {name, token} <- ctx.links, do: assert(alive?(token), "#{name} after")
  end
end
