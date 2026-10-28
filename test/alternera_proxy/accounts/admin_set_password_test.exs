defmodule AlterneraProxy.Accounts.AdminSetPasswordTest do
  @moduledoc """
  Covers `:admin_set_password` on `AlterneraProxy.Accounts.User` — the
  super-admin path for setting another user's password when the target has
  no other recovery option (most importantly with email disabled, but the
  action itself is not gated on that; see `AlterneraProxy.Licensing`'s
  `:multi_user` gate).

  Belt-and-braces authorization is the point of most of these tests, split
  across two layers (see the action's own moduledoc for why): a real
  `%User{}` actor that isn't a super admin gets `Ash.Error.Forbidden` from
  the resource's `policy action(:admin_set_password)`; an actor that isn't a
  real `%User{}` at all (`nil`, `SystemActor`) — which the resource's
  `SystemActor` and `AshAuthenticationInteraction` policy BYPASSES would
  otherwise let straight through — is stopped by the in-action validation
  instead, surfacing as `Ash.Error.Invalid`.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemActor

  # Matches AlterneraProxy.TestHelpers.create_user/1's own default password,
  # so a plain `create_user(%{})` (no password/password_confirmation
  # override needed) already sets this as the target's starting password.
  @old_password "password123"
  @new_password "new-password-456"

  defp auth_context, do: %{private: %{ash_authentication?: true}}

  defp sign_in(identity, password, context \\ auth_context()) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: context
    )
    |> Ash.read_one(authorize?: false)
  end

  defp admin_set_password(target, params, actor) do
    Ash.update(target, params, action: :admin_set_password, actor: actor)
  end

  defp valid_params(overrides \\ %{}) do
    Map.merge(
      %{password: @new_password, password_confirmation: @new_password},
      overrides
    )
  end

  describe "a super admin setting another user's password" do
    setup do
      admin = create_user(%{is_super_admin: true})
      target = create_user(%{})
      %{admin: admin, target: target}
    end

    test "succeeds, the old password stops working and the new one signs in",
         %{admin: admin, target: target} do
      assert {:ok, %User{} = updated} = admin_set_password(target, valid_params(), admin)
      assert updated.id == target.id

      assert {:error, _} = sign_in(to_string(target.email), @old_password)
      assert {:ok, %User{} = signed_in} = sign_in(to_string(target.email), @new_password)
      assert signed_in.id == target.id
    end

    test "forces a password change at next sign-in and clears setup_pending",
         %{admin: admin, target: target} do
      assert {:ok, updated} = admin_set_password(target, valid_params(), admin)
      assert updated.must_change_password
      refute updated.setup_pending
    end

    test "does not touch confirmed_at or email_change_confirmed_at (no email field is changing)",
         %{admin: admin, target: target} do
      refute target.confirmed_at
      refute target.email_change_confirmed_at

      assert {:ok, updated} = admin_set_password(target, valid_params(), admin)

      refute updated.confirmed_at
      refute updated.email_change_confirmed_at

      assert {:ok, reloaded} = Ash.get(User, target.id, authorize?: false)
      refute reloaded.confirmed_at
      refute reloaded.email_change_confirmed_at
    end

    test "revokes the target's existing tokens (log_out_everywhere fires on any hashed_password change)",
         %{admin: admin, target: target} do
      # A PLAIN sign-in (not a `token_type: :sign_in` one-time exchange
      # token, which is short-lived by design and not what `log_out_everywhere`
      # protects) — this is the actual session token ongoing authenticated
      # requests use, and revocation is what makes AshAuthentication.Jwt.verify/2
      # return :error for it afterward instead of successfully re-verifying
      # (confirmed empirically to track revocation for this token purpose,
      # unlike a :sign_in-purpose token's :sign_in_with_token exchange, which
      # depends on RejectDisabledUsers/expiry rather than this add-on).
      assert {:ok, %User{} = signed_in} = sign_in(to_string(target.email), @old_password)
      token = signed_in.__metadata__.token

      assert {:ok, _claims, _resource} = AshAuthentication.Jwt.verify(token, User)

      assert {:ok, _updated} = admin_set_password(target, valid_params(), admin)

      assert :error = AshAuthentication.Jwt.verify(token, User)
    end

    test "a mismatched password confirmation is rejected", %{admin: admin, target: target} do
      assert {:error, error} =
               admin_set_password(
                 target,
                 valid_params(%{password_confirmation: "something-else"}),
                 admin
               )

      assert inspect(error) =~ "confirmation"
    end

    test "a too-short password is rejected", %{admin: admin, target: target} do
      assert {:error, error} =
               admin_set_password(
                 target,
                 valid_params(%{password: "short", password_confirmation: "short"}),
                 admin
               )

      assert inspect(error) =~ "length" or inspect(error) =~ "min"
    end

    test "a disabled target is allowed (an admin may prep a password before re-enabling)",
         %{admin: admin, target: target} do
      disabled =
        Ash.update!(target, %{disabled: true}, action: :update_admin_status, authorize?: false)

      assert {:ok, updated} = admin_set_password(disabled, valid_params(), admin)
      assert updated.must_change_password
    end

    test "logs the actor and target ids, and never the password", %{admin: admin, target: target} do
      # The test env runs with `config :logger, level: :none`; raise it —
      # scoped to this one module, for just this one test — so the info-level
      # audit line reaches the capture handler. Same technique as
      # data_masker_invalid_pattern_test.exs.
      Logger.put_module_level(User, :info)
      on_exit(fn -> Logger.delete_module_level(User) end)

      log =
        capture_log(fn ->
          assert {:ok, _updated} = admin_set_password(target, valid_params(), admin)
        end)

      assert log =~ "Password set for user #{target.id} by super admin #{admin.id}"
      refute log =~ @new_password
    end
  end

  describe "self-targeting is refused" do
    test "a super admin cannot set their own password through this action" do
      admin = create_user(%{is_super_admin: true})

      assert {:error, error} = admin_set_password(admin, valid_params(), admin)
      assert inspect(error) =~ "Change Password"

      # Confirm it really didn't apply.
      assert {:ok, %User{}} = sign_in(to_string(admin.email), @old_password)
    end
  end

  describe "a real but non-super-admin actor is refused with Forbidden (the policy layer, not the validation)" do
    setup do
      target = create_user(%{})
      %{target: target}
    end

    test "a tenant admin actor is forbidden", %{target: target} do
      tenant = create_tenant()
      tenant_admin = create_user(%{})
      create_membership(tenant_admin, tenant, "tenant_admin")

      assert {:error, %Ash.Error.Forbidden{}} =
               admin_set_password(target, valid_params(), tenant_admin)

      assert {:ok, %User{}} = sign_in(to_string(target.email), @old_password)
    end

    test "a plain (non-admin) user actor is forbidden", %{target: target} do
      plain_user = create_user(%{})

      assert {:error, %Ash.Error.Forbidden{}} =
               admin_set_password(target, valid_params(), plain_user)

      assert {:ok, %User{}} = sign_in(to_string(target.email), @old_password)
    end
  end

  describe "an actor that isn't a real %User{} is refused by the in-action validation" do
    # Not Ash.Error.Forbidden here: Ash finalizes and VALIDATES a changeset
    # before it ever calls the policy authorizer (confirmed empirically —
    # see the action's moduledoc), so an unconditional validation always
    # wins. That costs nothing for these two: `nil` fails SuperAdminCheck
    # the same way a real non-admin user would, and SystemActor would
    # otherwise hit the resource's OWN `actor_attribute_equals(:system,
    # true)` policy BYPASS and skip every policy, including the one this
    # action added — the validation is the only thing that stops that case.
    test "a nil actor is refused" do
      target = create_user(%{})

      assert {:error, error} = admin_set_password(target, valid_params(), nil)
      assert inspect(error) =~ "super admin"

      assert {:ok, %User{}} = sign_in(to_string(target.email), @old_password)
    end

    test "a SystemActor is refused, not silently allowed through its own policy bypass" do
      target = create_user(%{})

      assert {:error, error} = admin_set_password(target, valid_params(), SystemActor.new())
      assert inspect(error) =~ "super admin"

      assert {:ok, %User{}} = sign_in(to_string(target.email), @old_password)
    end
  end

  describe ":multi_user licensing gate" do
    setup do
      Licensing.put_test_override(:features, %{multi_user: false})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      :ok
    end

    test "refused even for a genuine super admin when multi_user is off" do
      admin = create_user(%{is_super_admin: true})
      target = create_user(%{})

      assert {:error, error} = admin_set_password(target, valid_params(), admin)
      assert inspect(error) =~ "not available"

      # Free mode only allows the literal "admin" login through
      # (FreeModeAdminSignIn), so re-proving the OLD password still works
      # is checked directly on the stored hash rather than by signing in as
      # this non-admin target.
      assert {:ok, reloaded} = Ash.get(User, target.id, authorize?: false)
      assert reloaded.hashed_password == target.hashed_password
    end
  end
end
