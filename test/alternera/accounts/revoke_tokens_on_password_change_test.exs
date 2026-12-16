defmodule Alternera.Accounts.RevokeTokensOnPasswordChangeTest do
  @moduledoc """
  Covers `Alternera.Accounts.Changes.RevokeTokensOnPasswordChange`, the
  resource-level global change that replaces the (inert, see `user.ex`'s
  `apply_on_password_change? false` comment) `log_out_everywhere` add-on
  mechanism.

  The guard test is the point of this file: it enumerates every `:update`
  action on `User` whose changes include `HashPasswordChange` and drives
  each one through a real token-revocation assertion, so a FUTURE
  password-changing action added without wiring this up fails loudly here
  instead of silently reintroducing the hole this module closes.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.Changes.RevokeTokensOnPasswordChange
  alias Alternera.Accounts.User
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAuthentication.Jwt

  @password "password123"

  defp auth_context, do: %{private: %{ash_authentication?: true}}

  defp sign_in(identity, password) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: auth_context()
    )
    |> Ash.read_one(authorize?: false)
  end

  defp mint_token(user) do
    {:ok, signed_in} = sign_in(to_string(user.email), @password)
    signed_in.__metadata__.token
  end

  # For claim_initial_setup: the bootstrap admin's seeded password is random
  # and unknown, so there is no legitimate way to sign in as them first —
  # mint a token directly the way AshAuthentication itself does, to prove a
  # token that existed BEFORE the claim does not survive it.
  defp mint_token_directly(user) do
    {:ok, token, _claims} = Jwt.token_for_user(user, %{}, [])
    token
  end

  defp alive?(token) do
    match?({:ok, _claims, _resource}, Jwt.verify(token, User))
  end

  describe "guard: every action with HashPasswordChange is driven below" do
    test "the known, driven list matches the resource exactly" do
      actual =
        User
        |> ResourceInfo.actions()
        |> Enum.filter(fn action ->
          action.type == :update and Enum.any?(action.changes, &hash_password_change?/1)
        end)
        |> Enum.map(& &1.name)
        |> Enum.sort()

      known =
        Enum.sort([
          :change_password,
          :console_reset_password,
          :reset_password_with_token,
          :admin_set_password,
          :claim_initial_setup,
          :set_guest_password
        ])

      assert actual == known,
             "An update action with HashPasswordChange was added or removed " <>
               "(found: #{inspect(actual)}, this test drives: #{inspect(known)}) — " <>
               "add a case to this file's per-action tests below AND update `known` here."
    end

    defp hash_password_change?(%{
           change: {AshAuthentication.Strategy.Password.HashPasswordChange, _}
         }),
         do: true

    defp hash_password_change?(%{change: AshAuthentication.Strategy.Password.HashPasswordChange}),
      do: true

    defp hash_password_change?(_), do: false
  end

  describe "each password-changing action revokes existing tokens" do
    test ":change_password" do
      user = create_user(%{password: @password})
      token = mint_token(user)
      assert alive?(token)

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   current_password: @password,
                   password: "brand-new-password-1",
                   password_confirmation: "brand-new-password-1"
                 },
                 action: :change_password,
                 actor: user
               )

      refute alive?(token)
    end

    test ":console_reset_password" do
      user = create_user(%{password: @password})
      token = mint_token(user)
      assert alive?(token)

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{password: "brand-new-password-2"},
                 action: :console_reset_password,
                 authorize?: false
               )

      refute alive?(token)
    end

    test ":admin_set_password" do
      admin = create_user(%{is_super_admin: true})
      target = create_user(%{password: @password})
      token = mint_token(target)
      assert alive?(token)

      assert {:ok, _} =
               Ash.update(
                 target,
                 %{
                   password: "brand-new-password-3",
                   password_confirmation: "brand-new-password-3"
                 },
                 action: :admin_set_password,
                 actor: admin
               )

      refute alive?(token)
    end

    test ":set_guest_password" do
      user = create_user(%{password: @password})
      token = mint_token(user)
      assert alive?(token)

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   password: "brand-new-password-5",
                   password_confirmation: "brand-new-password-5"
                 },
                 action: :set_guest_password,
                 authorize?: false
               )

      refute alive?(token)
    end

    test ":claim_initial_setup" do
      user =
        create_user(%{is_super_admin: true})
        |> Ash.Seed.update!(%{setup_pending: true})

      token = mint_token_directly(user)
      assert alive?(token)

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   password: "brand-new-password-4",
                   password_confirmation: "brand-new-password-4"
                 },
                 action: :claim_initial_setup,
                 authorize?: false
               )

      refute alive?(token)
    end
  end

  # F56: an API key is not a token. `POST /api/auth/api-keys` trades a
  # password for a key valid up to a year, and every recovery step left it
  # working.
  describe "each password-changing action disables the user's API keys" do
    alias Alternera.Accounts.{ApiKey, ApiKeyCache}

    defp key_for(user) do
      tenant = create_tenant()
      create_membership(user, tenant)
      create_api_key(user, tenant, %{role: :log_viewer})
    end

    defp disabled?(key), do: Ash.get!(ApiKey, key.id, authorize?: false).disabled

    test ":change_password" do
      user = create_user(%{password: @password})
      key = key_for(user)
      other = key_for(create_user(%{}))

      # A cached authentication must not outlive the change either.
      ApiKeyCache.put("f56-raw-key-#{key.id}", user)
      assert {:ok, _} = ApiKeyCache.lookup("f56-raw-key-#{key.id}", 60_000)

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   current_password: @password,
                   password: "brand-new-password-1",
                   password_confirmation: "brand-new-password-1"
                 },
                 action: :change_password,
                 actor: user
               )

      assert disabled?(key)
      refute disabled?(other)
      assert ApiKeyCache.lookup("f56-raw-key-#{key.id}", 60_000) == :miss
    end

    test ":console_reset_password" do
      user = create_user(%{password: @password})
      key = key_for(user)

      assert {:ok, _} =
               Ash.update(user, %{password: "brand-new-password-2"},
                 action: :console_reset_password,
                 authorize?: false
               )

      assert disabled?(key)
    end

    test ":admin_set_password" do
      admin = create_user(%{is_super_admin: true})
      target = create_user(%{password: @password})
      key = key_for(target)

      assert {:ok, _} =
               Ash.update(
                 target,
                 %{
                   password: "brand-new-password-3",
                   password_confirmation: "brand-new-password-3"
                 },
                 action: :admin_set_password,
                 actor: admin
               )

      assert disabled?(key)
    end

    test ":reset_password_with_token" do
      user = create_user(%{password: @password})
      key = key_for(user)

      {:ok, reset_token, _claims} =
        Jwt.token_for_user(user, %{"act" => "reset_password_with_token"},
          purpose: :password_reset
        )

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   reset_token: reset_token,
                   password: "brand-new-password-5",
                   password_confirmation: "brand-new-password-5"
                 },
                 action: :reset_password_with_token,
                 authorize?: false
               )

      assert disabled?(key)
    end

    test "an update that does not change the password leaves them alone" do
      user = create_user(%{password: @password})
      key = key_for(user)

      assert {:ok, _} = Ash.update(user, %{}, action: :record_sign_in, actor: user)
      refute disabled?(key)
    end
  end

  describe ":reset_password_with_token — ordering: revocation must precede the fresh token" do
    test "the old token dies AND the action's own returned token verifies" do
      user = create_user(%{password: @password})
      old_token = mint_token(user)
      assert alive?(old_token)

      {:ok, reset_token, _claims} =
        Jwt.token_for_user(user, %{"act" => "reset_password_with_token"},
          purpose: :password_reset
        )

      assert {:ok, updated} =
               Ash.update(
                 user,
                 %{
                   reset_token: reset_token,
                   password: "brand-new-password-5",
                   password_confirmation: "brand-new-password-5"
                 },
                 action: :reset_password_with_token,
                 authorize?: false
               )

      new_token = updated.__metadata__.token

      # The regression an after_action-based implementation would cause:
      # the fresh token would be minted, then immediately revoked by a
      # revocation hook that ran too late.
      refute alive?(old_token)
      assert alive?(new_token)
    end
  end

  describe "atomic path: actions that never touch hashed_password are unaffected" do
    # Every update action on User sets `require_atomic? false` today, so no
    # action exercises atomic/3 end to end; assert the callback's contract
    # directly so an atomic-eligible action added later is covered.
    test "atomic/3 is a no-op unless hashed_password is changing, and then refuses atomic execution" do
      user = create_user(%{})

      untouched = Ash.Changeset.new(user)
      assert {:ok, ^untouched} = RevokeTokensOnPasswordChange.atomic(untouched, [], %{})

      staged = Ash.Changeset.force_change_attribute(untouched, :hashed_password, "new-hash")
      assert {:not_atomic, _reason} = RevokeTokensOnPasswordChange.atomic(staged, [], %{})
    end

    test "the primary :update action revokes nothing" do
      admin = create_user(%{is_super_admin: true})
      target = create_user(%{password: @password})
      token = mint_token(target)

      assert {:ok, _} = Ash.update(target, %{name: "Renamed"}, action: :update, actor: admin)
      assert alive?(token)
    end

    test "record_sign_in does not revoke tokens" do
      user = create_user(%{password: @password})
      token = mint_token(user)

      assert {:ok, _} = Ash.update(user, %{}, action: :record_sign_in, actor: user)
      assert alive?(token)
    end

    test "update_preferences does not revoke tokens" do
      user = create_user(%{password: @password})
      token = mint_token(user)

      assert {:ok, _} =
               Ash.update(user, %{timezone: "America/New_York"},
                 action: :update_preferences,
                 actor: user
               )

      assert alive?(token)
    end
  end

  describe "handle_revocation_result/2 — fail-closed vs fail-open policy" do
    # Deliberately does not build a FULLY valid changeset per action (each
    # has its own argument/validation requirements unrelated to this
    # function) — this compares the error count before/after, which is
    # robust to whatever else the changeset already did or didn't have
    # wrong, and is what actually distinguishes "added an error" (fails
    # closed) from "left it alone" (fails open).
    defp changeset_for(user, action, opts) do
      Ash.Changeset.for_update(user, action, %{}, opts)
    end

    test "a successful revocation (:ok) always returns the changeset unchanged" do
      user = create_user(%{})
      changeset = changeset_for(user, :change_password, actor: user)

      result = RevokeTokensOnPasswordChange.handle_revocation_result(:ok, changeset)
      assert result == changeset
    end

    test "a revocation failure on :change_password adds an error (fails closed)" do
      user = create_user(%{})
      changeset = changeset_for(user, :change_password, actor: user)
      errors_before = length(changeset.errors)

      result = RevokeTokensOnPasswordChange.handle_revocation_result({:error, :boom}, changeset)

      assert length(result.errors) > errors_before
    end

    test "a revocation failure on :admin_set_password adds an error (fails closed)" do
      user = create_user(%{})
      changeset = changeset_for(user, :admin_set_password, actor: user)
      errors_before = length(changeset.errors)

      result = RevokeTokensOnPasswordChange.handle_revocation_result({:error, :boom}, changeset)

      assert length(result.errors) > errors_before
    end

    test "a revocation failure on :reset_password_with_token adds an error (fails closed)" do
      user = create_user(%{})
      changeset = changeset_for(user, :reset_password_with_token, authorize?: false)
      errors_before = length(changeset.errors)

      result = RevokeTokensOnPasswordChange.handle_revocation_result({:error, :boom}, changeset)

      assert length(result.errors) > errors_before
    end

    test "a revocation failure on :console_reset_password does NOT add an error (fails open)" do
      user = create_user(%{})
      changeset = changeset_for(user, :console_reset_password, authorize?: false)
      errors_before = length(changeset.errors)

      result = RevokeTokensOnPasswordChange.handle_revocation_result({:error, :boom}, changeset)

      assert result == changeset
      assert length(result.errors) == errors_before
    end
  end
end
