defmodule AlterneraProxy.Accounts.DisabledUserAuthTest do
  @moduledoc """
  A disabled user must not be able to authenticate through ANY path: password
  sign-in, sign-in token exchange, API key, per-request session lookup
  (get_by_subject), the password reset flow — and disabling revokes all
  previously issued tokens.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.{ApiKey, Tenant, User}
  alias AshAuthentication.Strategy.Password

  @password "password123"

  defp auth_context, do: %{private: %{ash_authentication?: true}}

  defp sign_in(identity, password, context \\ auth_context()) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: context
    )
    |> Ash.read_one(authorize?: false)
  end

  # Sets disabled directly, bypassing update_admin_status, so tests can
  # isolate the lookup filters from the token revocation that action adds.
  defp disable_without_revocation!(user) do
    Ash.Seed.update!(user, %{disabled: true})
  end

  test "password sign-in is refused for a disabled user" do
    user = create_user(%{})
    disable_without_revocation!(user)

    assert {:error, _} = sign_in(to_string(user.email), @password)
  end

  test "a sign-in token minted before the disable cannot be exchanged" do
    user = create_user(%{})

    sign_in_context = Map.put(auth_context(), :token_type, :sign_in)
    assert {:ok, %User{} = signed_in} = sign_in(to_string(user.email), @password, sign_in_context)
    token = signed_in.__metadata__.token

    disable_without_revocation!(user)

    assert {:error, _} =
             User
             |> Ash.Query.for_read(:sign_in_with_token, %{token: token}, context: auth_context())
             |> Ash.read_one(authorize?: false)
  end

  test "disabling via update_admin_status revokes existing tokens permanently" do
    user = create_user(%{})

    sign_in_context = Map.put(auth_context(), :token_type, :sign_in)
    assert {:ok, %User{} = signed_in} = sign_in(to_string(user.email), @password, sign_in_context)
    token = signed_in.__metadata__.token

    user = Ash.update!(user, %{disabled: true}, action: :update_admin_status, authorize?: false)
    # Re-enable: the account may sign in again, but pre-disable tokens stay dead.
    Ash.update!(user, %{disabled: false}, action: :update_admin_status, authorize?: false)

    assert {:error, _} =
             User
             |> Ash.Query.for_read(:sign_in_with_token, %{token: token}, context: auth_context())
             |> Ash.read_one(authorize?: false)

    assert {:ok, %User{}} = sign_in(to_string(user.email), @password)
  end

  describe "API key sign-in" do
    setup do
      user = create_user(%{})

      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Disabled Auth #{System.unique_integer()}"})
        |> Ash.create!(authorize?: false)

      api_key =
        ApiKey
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          user_id: user.id,
          name: "Key #{System.unique_integer()}",
          role: :log_viewer,
          expires_at: DateTime.add(DateTime.utc_now(), 30, :day)
        })
        |> Ash.create!(authorize?: false)

      %{user: user, plaintext_key: api_key.__metadata__.plaintext_api_key}
    end

    defp api_key_sign_in(plaintext_key) do
      User
      |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: plaintext_key},
        context: auth_context()
      )
      |> Ash.read_one(authorize?: false)
    end

    test "a valid key authenticates an enabled owner", %{
      user: user,
      plaintext_key: plaintext_key
    } do
      assert {:ok, %User{} = signed_in} = api_key_sign_in(plaintext_key)
      assert signed_in.id == user.id
    end

    test "a valid key stops authenticating when its owner is disabled", %{
      user: user,
      plaintext_key: plaintext_key
    } do
      disable_without_revocation!(user)

      assert {:error, _} = api_key_sign_in(plaintext_key)
    end
  end

  test "get_by_subject (session lookup) excludes disabled users" do
    user = create_user(%{})
    subject = AshAuthentication.user_to_subject(user)

    lookup = fn ->
      User
      |> Ash.Query.for_read(:get_by_subject, %{subject: subject}, context: auth_context())
      |> Ash.read_one(authorize?: false)
    end

    assert {:ok, %User{}} = lookup.()

    disable_without_revocation!(user)

    assert {:ok, nil} = lookup.()
  end

  test "get_by_email (reset request lookup) excludes disabled users" do
    user = create_user(%{})

    lookup = fn ->
      User
      |> Ash.Query.for_read(:get_by_email, %{email: to_string(user.email)})
      |> Ash.read_one(authorize?: false)
    end

    assert {:ok, %User{}} = lookup.()

    disable_without_revocation!(user)

    assert {:ok, nil} = lookup.()
  end

  test "a disabled user cannot change their password" do
    user = create_user(%{})
    user = disable_without_revocation!(user)

    assert {:error, error} =
             user
             |> Ash.Changeset.for_update(
               :change_password,
               %{
                 current_password: @password,
                 password: "newpassword123",
                 password_confirmation: "newpassword123"
               },
               actor: user,
               authorize?: false
             )
             |> Ash.update()

    assert inspect(error) =~ "account is disabled"
  end

  test "a disabled user cannot reset their password with a valid token" do
    user = create_user(%{})

    strategy = AshAuthentication.Info.strategy!(User, :password)

    assert {:ok, reset_token} = Password.reset_token_for(strategy, user)

    user = disable_without_revocation!(user)

    assert {:error, error} =
             user
             |> Ash.Changeset.for_update(
               :reset_password_with_token,
               %{
                 reset_token: reset_token,
                 password: "newpassword123",
                 password_confirmation: "newpassword123"
               },
               authorize?: false
             )
             |> Ash.update()

    assert inspect(error) =~ "not available for this account"
  end
end
