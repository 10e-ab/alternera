defmodule AlterneraProxy.Accounts.LicensedAdminAliasTest do
  @moduledoc """
  Covers the three-case behaviour of
  `AlterneraProxy.Accounts.Preparations.FreeModeAdminSignIn` once `multi_user`
  is enabled (a full PRO licence, or a subset key that grants only
  `multi_user`):

    1. `multi_user` OFF is covered by `FreeModeSignInTest` (unchanged).
    2. `multi_user` ON, super admin still at the seeded address
       (`AlterneraProxy.Admin.seeded_email/0`) — `admin` keeps resolving to
       the super admin, and every OTHER identity must pass through
       untouched (this is the case most likely to break: getting it wrong
       locks out every non-admin account on a licensed installation).
    3. `multi_user` ON, super admin's address changed away from the seed —
       full no-op; `admin` is just an ordinary, non-matching login.

  Each test creates its own super admin so the fixture's email can be
  pinned to (or deliberately moved off) the seeded address — sharing a
  module-level admin would leave the "which admin is oldest" tiebreak
  ambiguous once a test needs a second super admin.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_user: 1]

  alias AlterneraProxy.Accounts.User

  @password "password123"

  defp sign_in(identity, password) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read_one(authorize?: false)
  end

  # Models a subset licence key that grants ONLY multi_user, distinct from a
  # full PRO licence — :pro stays false, only the :multi_user feature flips.
  defp set_multi_user_only do
    AlterneraProxy.Licensing.put_test_override(:pro, false)
    AlterneraProxy.Licensing.put_test_override(:features, %{multi_user: true})
  end

  describe "multi_user on, super admin still at the seeded address (case 2)" do
    setup do
      set_multi_user_only()

      admin =
        create_user(%{is_super_admin: true, email: AlterneraProxy.Admin.seeded_email()})

      other = create_user(%{})
      %{admin: admin, other: other}
    end

    test "\"admin\" still resolves to the super admin", %{admin: admin} do
      assert {:ok, %User{} = user} = sign_in("admin", @password)
      assert user.id == admin.id
    end

    test "accepts admin case-insensitively with surrounding whitespace", %{admin: admin} do
      assert {:ok, %User{} = user} = sign_in("  ADMIN ", @password)
      assert user.id == admin.id
    end

    test "a different account's real email passes through untouched (does not get denied)",
         %{other: other} do
      assert {:ok, %User{} = user} = sign_in(to_string(other.email), @password)
      assert user.id == other.id
    end

    test "a different account's WRONG password is still just a wrong-password failure (not a deny-all)",
         %{other: other} do
      assert {:error, _} = sign_in(to_string(other.email), "not-the-password")
    end

    test "the super admin's own real (seeded) email also still works", %{admin: admin} do
      assert {:ok, %User{} = user} = sign_in(to_string(admin.email), @password)
      assert user.id == admin.id
    end

    test "an unknown identity is simply not found, same as ordinary email sign-in" do
      assert {:error, _} = sign_in("nobody@example.com", @password)
    end
  end

  describe "multi_user on, super admin's address changed away from the seed (case 3)" do
    setup do
      set_multi_user_only()

      admin =
        create_user(%{is_super_admin: true, email: AlterneraProxy.Admin.seeded_email()})

      # Ash.Seed bypasses the :update action (and therefore the
      # confirm_change add-on's inhibit_updates?), so this writes the
      # address directly rather than merely queuing an unconfirmed change.
      admin = Ash.Seed.update!(admin, %{email: "ops-team@example.com"})

      other = create_user(%{})
      %{admin: admin, other: other}
    end

    test "\"admin\" no longer resolves — ordinary non-matching login" do
      assert {:error, _} = sign_in("admin", @password)
    end

    test "the super admin signs in with their real, changed email", %{admin: admin} do
      assert {:ok, %User{} = user} = sign_in(to_string(admin.email), @password)
      assert user.id == admin.id
    end

    test "other accounts are unaffected", %{other: other} do
      assert {:ok, %User{} = user} = sign_in(to_string(other.email), @password)
      assert user.id == other.id
    end
  end

  describe "multi_user on, super-admin lookup fails (fail-closed)" do
    setup do
      set_multi_user_only()
      # No super admin exists at all in this test's data.
      :ok
    end

    test "\"admin\" is denied rather than falling through to a literal match" do
      assert {:error, _} = sign_in("admin", @password)
    end
  end
end
