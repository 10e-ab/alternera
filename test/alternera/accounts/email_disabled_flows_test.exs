defmodule Alternera.Accounts.EmailDisabledFlowsTest do
  @moduledoc """
  Covers the account flows that would normally mail something, with email
  disabled via `Alternera.SystemSettings.put_test_override(:email, ...)`:

    * registering a new user sends no confirmation email, and the user can
      still sign in unconfirmed (`:sign_in_with_password` has no
      confirmation-required preparation).
    * `request_password_reset_token` is silently ignored, the same
      observable outcome as an unknown email or a Free-mode installation.
    * `:change_email` is refused for everyone but a super admin, since
      nobody could prove they read the new address. A super admin's applies
      IMMEDIATELY instead of mailing a confirmation link (`SendEmailChangeConfirmationEmail`'s
      auto-confirm path), sends no mail at all (neither the confirmation nor
      the old-address warning), and does not touch the unrelated
      `:confirmed_at` field.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_user: 1]
  import Swoosh.TestAssertions

  alias Alternera.Accounts.User
  alias Alternera.SystemSettings

  @password "password123"

  setup do
    SystemSettings.put_test_override(:email, %{enabled: false})
    :ok
  end

  describe "registration" do
    test "sends no confirmation email, and the user stays confirmed_at: nil" do
      user = create_user(%{password: @password})

      refute user.confirmed_at
      assert_no_email_sent()

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      refute reloaded.confirmed_at
    end

    test "an unconfirmed user can still sign in (no confirmation-required gate on sign-in)" do
      user = create_user(%{password: @password})
      refute user.confirmed_at

      assert {:ok, %User{}} =
               User
               |> Ash.Query.for_read(
                 :sign_in_with_password,
                 %{email: to_string(user.email), password: @password},
                 context: %{private: %{ash_authentication?: true}}
               )
               |> Ash.read_one(authorize?: false)
    end
  end

  describe "request_password_reset_token" do
    test "is ignored (no email sent), returning :ok the same as an unknown email" do
      user = create_user(%{password: @password})

      assert :ok =
               User
               |> Ash.ActionInput.for_action(:request_password_reset_token, %{
                 email: to_string(user.email)
               })
               |> Ash.run_action(authorize?: false)

      assert_no_email_sent()
    end
  end

  describe ":change_email with email disabled" do
    setup do
      user = create_user(%{password: @password, is_super_admin: true})
      %{user: user}
    end

    test "is refused for a user who is no super admin" do
      user = create_user(%{password: @password})

      assert {:error, error} =
               Ash.update(user, %{email: "unproven@test.com", current_password: @password},
                 action: :change_email,
                 actor: user
               )

      assert Exception.message(error) =~ "super admin"
      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    test "applies the new address immediately, with no mail sent", %{user: user} do
      new_email = "auto-confirmed@test.com"

      assert {:ok, updated} =
               Ash.update(user, %{email: new_email, current_password: @password},
                 action: :change_email,
                 actor: user
               )

      # Same contract as the mailed path: the returned struct still carries
      # the OLD address (inhibit_updates? cleared it from this changeset
      # before commit) — the caller must reload to see the applied change.
      assert to_string(updated.email) == to_string(user.email)

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert to_string(reloaded.email) == new_email

      assert_no_email_sent()
    end

    test "does not touch the unrelated :confirmed_at field", %{user: user} do
      refute user.confirmed_at

      assert {:ok, _updated} =
               Ash.update(
                 user,
                 %{email: "confirmed-at-check@test.com", current_password: @password},
                 action: :change_email,
                 actor: user
               )

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      refute reloaded.confirmed_at
      # The confirm_change add-on's OWN confirmed_at_field did get stamped —
      # that's the proof the auto-confirm path actually ran.
      assert %DateTime{} = reloaded.email_change_confirmed_at
    end

    test "a wrong current password is still refused, and nothing is applied", %{user: user} do
      assert {:error, _error} =
               Ash.update(user, %{email: "should-not-apply@test.com", current_password: "wrong"},
                 action: :change_email,
                 actor: user
               )

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
      assert_no_email_sent()
    end
  end
end
