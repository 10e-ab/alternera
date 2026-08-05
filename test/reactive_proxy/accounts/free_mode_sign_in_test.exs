defmodule ReactiveProxy.Accounts.FreeModeSignInTest do
  # async: false — toggles the global :pro flag.
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers
  import Swoosh.TestAssertions

  alias ReactiveProxy.Accounts.User

  @password "password123"

  setup do
    original = Application.get_env(:reactive_proxy, :pro)
    on_exit(fn -> Application.put_env(:reactive_proxy, :pro, original) end)

    admin = create_user(%{is_super_admin: true})
    %{admin: admin}
  end

  defp set_pro(value), do: Application.put_env(:reactive_proxy, :pro, value)

  # User creation in setup sends a confirmation email; drain it so the
  # reset-flow assertions only see emails from the action under test.
  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  defp sign_in(identity, password) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read_one(authorize?: false)
  end

  describe "free mode" do
    setup do
      set_pro(false)
      :ok
    end

    test "signs in the super admin with username admin", %{admin: admin} do
      assert {:ok, %User{} = user} = sign_in("admin", @password)
      assert user.id == admin.id
    end

    test "accepts admin case-insensitively with surrounding whitespace", %{admin: admin} do
      assert {:ok, %User{} = user} = sign_in("  ADMIN ", @password)
      assert user.id == admin.id
    end

    test "rejects the underlying email as a login", %{admin: admin} do
      assert {:error, _} = sign_in(to_string(admin.email), @password)
    end

    test "rejects admin with a wrong password" do
      assert {:error, _} = sign_in("admin", "wrong-password")
    end

    test "resolves admin to the super admin, not other users" do
      other = create_user(%{})
      refute other.is_super_admin

      assert {:ok, %User{is_super_admin: true}} = sign_in("admin", @password)
    end

    test "does not resolve admin to a disabled super admin", %{admin: admin} do
      Ash.update!(admin, %{disabled: true}, action: :update_admin_status, authorize?: false)

      assert {:error, _} = sign_in("admin", @password)
    end

    test "silently ignores password reset requests without sending email", %{admin: admin} do
      flush_emails()

      assert :ok =
               User
               |> Ash.ActionInput.for_action(:request_password_reset_token, %{
                 email: to_string(admin.email)
               })
               |> Ash.run_action(authorize?: false)

      assert_no_email_sent()
    end

    test "refuses password reset with a token", %{admin: admin} do
      assert {:error, error} =
               admin
               |> Ash.Changeset.for_update(
                 :reset_password_with_token,
                 %{
                   reset_token: "any-token",
                   password: "newpassword123",
                   password_confirmation: "newpassword123"
                 },
                 authorize?: false
               )
               |> Ash.update()

      assert inspect(error) =~ "not available on this installation"
    end
  end

  describe "pro mode" do
    setup do
      set_pro(true)
      :ok
    end

    test "signs in with the email as before", %{admin: admin} do
      assert {:ok, %User{} = user} = sign_in(to_string(admin.email), @password)
      assert user.id == admin.id
    end

    test "does not accept admin as a login" do
      assert {:error, _} = sign_in("admin", @password)
    end

    test "still sends password reset emails", %{admin: admin} do
      flush_emails()

      assert :ok =
               User
               |> Ash.ActionInput.for_action(:request_password_reset_token, %{
                 email: to_string(admin.email)
               })
               |> Ash.run_action(authorize?: false)

      assert_email_sent()
    end
  end
end
