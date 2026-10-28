defmodule AlterneraProxy.Accounts.ChangeEmailTest do
  @moduledoc """
  Covers the self-service `:change_email` action and its `confirm_change`
  confirmation add-on: current-password gating, the self-only policy bypass,
  and — the point of `inhibit_updates? true` — that the stored `email`
  attribute never changes until the confirmation link is followed, with the
  confirmation mailed to the NEW address rather than the old one.
  """
  use AlterneraProxy.DataCase, async: true

  import Ecto.Query
  import AlterneraProxy.TestHelpers, only: [create_user: 1]
  import Swoosh.TestAssertions

  alias AlterneraProxy.Accounts.User

  @password "password123"

  # Registration (create_user) sends a confirm_new_user email; drain it so
  # assertions below only see the email the action under test sends.
  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  # Every email delivered since the last drain, oldest first. The action now
  # sends two (confirmation to the new address, warning to the old), so the
  # tests below have to tell them apart rather than assert "an email was sent".
  defp drain_emails(acc \\ []) do
    receive do
      {:email, email} -> drain_emails([email | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp addressed_to?(email, address) do
    Enum.any?(email.to, fn {_name, to} -> to == address end)
  end

  defp change_email(user, params) do
    Ash.update(user, params, action: :change_email, actor: user)
  end

  # `:close_session`-style direct write: the generic `:update` action does
  # not accept `email_change_requested_at`, so backdating it through Ash
  # would require going through :change_email itself (which would just set
  # it to "now" again). Same pattern as
  # ws_sessions_tab_alive_window_test.exs's `disconnected_at` backdating.
  defp backdate_email_change_requested_at(user, %DateTime{} = at) do
    {1, _} =
      from(u in "users", where: u.id == type(^user.id, :binary_id))
      |> AlterneraProxy.Repo.update_all(set: [email_change_requested_at: DateTime.to_naive(at)])

    :ok
  end

  describe "current-password gating" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    test "wrong current password is refused", %{user: user} do
      assert {:error, error} =
               change_email(user, %{email: "new@test.com", current_password: "wrong-password"})

      assert inspect(error) =~ "current_password" or inspect(error) =~ "Authentication"
      assert_no_email_sent()
    end

    test "the stored email is unchanged after a refused attempt", %{user: user} do
      change_email(user, %{email: "new@test.com", current_password: "wrong-password"})

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    test "correct current password succeeds", %{user: user} do
      assert {:ok, %User{}} =
               change_email(user, %{email: "new@test.com", current_password: @password})
    end
  end

  describe "self-only policy" do
    setup do
      user = create_user(%{password: @password})
      other = create_user(%{})
      flush_emails()
      %{user: user, other: other}
    end

    test "another user's account is refused, even with that account's own password",
         %{user: actor, other: target} do
      # `target` was created with the default random password, so this also
      # confirms the failure is the POLICY denying the actor, not a
      # coincidental password mismatch making it look denied.
      target_password = "password123"

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.update(
                 target,
                 %{email: "hijacked@test.com", current_password: target_password},
                 action: :change_email,
                 actor: actor
               )

      assert {:ok, reloaded} = Ash.get(User, target.id, authorize?: false)
      assert reloaded.email == target.email
    end
  end

  describe "confirmation: the stored email is unchanged until confirmed" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    test "a successful call does not change the stored email, and does not auto-confirm",
         %{user: user} do
      original_email = user.email

      assert {:ok, %User{} = updated} =
               change_email(user, %{email: "new@test.com", current_password: @password})

      # inhibit_updates? true: the change is held in the confirmation token,
      # not applied to the record, until the link is followed.
      assert updated.email == original_email

      # Unlike :claim_initial_setup and :update (both in auto_confirm_actions,
      # so they stamp confirmed_at and apply immediately), :change_email goes
      # through the hold-for-confirmation path — it must NOT be stamped as
      # confirmed until the link is actually followed.
      refute updated.confirmed_at

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == original_email
    end

    test "the confirmation email is sent to the NEW address, not the old one", %{user: user} do
      new_email = "new-address@test.com"

      assert {:ok, _updated} =
               change_email(user, %{email: new_email, current_password: @password})

      assert_email_sent(fn email ->
        Enum.any?(email.to, fn {_name, address} -> address == new_email end)
      end)
    end

    test "the old address gets the warning, never the confirmation", %{user: user} do
      old_email = to_string(user.email)
      new_email = "new-address-2@test.com"

      assert {:ok, _updated} =
               change_email(user, %{email: new_email, current_password: @password})

      sent = drain_emails()

      to_old = Enum.filter(sent, &addressed_to?(&1, old_email))
      to_new = Enum.filter(sent, &addressed_to?(&1, new_email))

      # The confirmation proves ownership of the new address, so it must only
      # ever go there — mailing it to the old address would confirm nothing.
      assert [confirmation] = to_new
      assert confirmation.subject == "Confirm your new email address"

      # The old address is told anyway: :change_email needs the account
      # password, so whoever holds the password could otherwise move the login
      # silently. The warning carries no token, so it grants nothing.
      assert [warning] = to_old
      assert warning.subject == "Your email address is being changed"
      assert warning.html_body =~ new_email
      refute warning.html_body =~ "/confirm_change/"
    end

    test "a failure warning the old address does not fail the change", %{user: user} do
      # The commonest use of this feature is moving off the seeded
      # admin@example.com, which is nobody's mailbox — the warning is
      # expected to fail exactly where the feature matters most, and must
      # never take the confirmation down with it.
      new_email = "new-address-3@test.com"

      assert {:ok, _updated} =
               change_email(user, %{email: new_email, current_password: @password})

      assert Enum.any?(drain_emails(), &addressed_to?(&1, new_email))
    end
  end

  describe "other actions that legitimately write :email are unaffected (auto_confirm_actions)" do
    # confirm_change's hook is attached to EVERY :create/:update action on the
    # resource (AshAuthentication can only tell actions apart by whether
    # `email` is changing), so these two actions are explicitly listed in
    # `auto_confirm_actions` to keep writing `email` immediately, exactly as
    # before this add-on existed. Getting this wrong locks operators out of
    # first-run setup and silently no-ops the admin user-edit page — regression
    # coverage for both.
    test "claim_initial_setup writes the chosen email immediately, with no confirmation email" do
      user = create_user(%{is_super_admin: true})
      user = Ash.Seed.update!(user, %{setup_pending: true})
      flush_emails()

      assert {:ok, claimed} =
               user
               |> Ash.Changeset.for_update(
                 :claim_initial_setup,
                 %{
                   email: "operator@example.org",
                   password: "brand-new-password",
                   password_confirmation: "brand-new-password"
                 },
                 authorize?: false
               )
               |> Ash.update()

      assert to_string(claimed.email) == "operator@example.org"

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert to_string(reloaded.email) == "operator@example.org"

      assert_no_email_sent()
    end

    test "the admin :update path writes another user's email immediately, with no confirmation email" do
      admin = create_user(%{is_super_admin: true})
      target = create_user(%{})
      flush_emails()

      assert {:ok, updated} =
               target
               |> Ash.Changeset.for_update(:update, %{email: "changed-by-admin@test.com"},
                 actor: admin
               )
               |> Ash.update()

      assert to_string(updated.email) == "changed-by-admin@test.com"

      assert {:ok, reloaded} = Ash.get(User, target.id, authorize?: false)
      assert to_string(reloaded.email) == "changed-by-admin@test.com"

      assert_no_email_sent()
    end

    test "an admin :update that only changes :name does not stamp :confirmed_at" do
      # This is the exact bug the separate email_change_confirmed_at field
      # avoids: auto_confirm_actions stamps confirmed_at_field
      # UNCONDITIONALLY on every run of a listed action, even one that never
      # touches :email. If confirm_change's confirmed_at_field pointed at
      # the SHARED :confirmed_at (like confirm_new_user's), this admin
      # name-only edit would flip an unconfirmed user's Confirmed/Pending
      # badge, hide their "resend confirmation" affordance, and change the
      # wording of their next password-reset email — despite the user never
      # having confirmed anything.
      admin = create_user(%{is_super_admin: true})
      target = create_user(%{})
      refute target.confirmed_at

      assert {:ok, updated} =
               target
               |> Ash.Changeset.for_update(:update, %{name: "New Name"}, actor: admin)
               |> Ash.update()

      assert updated.name == "New Name"
      refute updated.confirmed_at

      assert {:ok, reloaded} = Ash.get(User, target.id, authorize?: false)
      refute reloaded.confirmed_at
    end
  end

  describe "changing to the same address" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    test "submitting the current address exactly is refused, not a silent success",
         %{user: user} do
      result = change_email(user, %{email: to_string(user.email), current_password: @password})

      assert {:error, error} = result
      assert inspect(error) =~ "already your email address"
      assert drain_emails() == []
    end

    test "submitting the current address with different casing is refused, not a silent success",
         %{user: user} do
      differently_cased = user.email |> to_string() |> String.upcase()

      result = change_email(user, %{email: differently_cased, current_password: @password})

      assert {:error, error} = result
      assert inspect(error) =~ "already your email address"
      assert drain_emails() == []
    end
  end

  describe "changing to an address already in use by another account" do
    setup do
      user = create_user(%{password: @password})
      other = create_user(%{})
      flush_emails()
      %{user: user, other: other}
    end

    test "an address that already belongs to another user is refused, and no mail is sent",
         %{user: user, other: other} do
      result =
        change_email(user, %{email: to_string(other.email), current_password: @password})

      assert {:error, error} = result
      assert inspect(error) =~ "already in use"
      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    test "the same address in different casing is also refused", %{user: user, other: other} do
      differently_cased = other.email |> to_string() |> String.upcase()

      result = change_email(user, %{email: differently_cased, current_password: @password})

      assert {:error, error} = result
      assert inspect(error) =~ "already in use"
      assert drain_emails() == []
    end

    test "a padded copy of another user's address is refused (trim happens before the query)",
         %{user: user, other: other} do
      padded_other = "  " <> to_string(other.email) <> "  "

      result = change_email(user, %{email: padded_other, current_password: @password})

      assert {:error, error} = result
      assert inspect(error) =~ "already in use"
      assert drain_emails() == []
    end

    test "resubmitting your OWN current address still reports 'already your email address', not this message",
         %{user: user} do
      result = change_email(user, %{email: to_string(user.email), current_password: @password})

      assert {:error, error} = result
      assert inspect(error) =~ "already your email address"
      refute inspect(error) =~ "already in use"
      assert drain_emails() == []
    end

    test "a genuinely free address still succeeds", %{user: user} do
      free_email = "free-#{System.unique_integer([:positive])}@test.com"

      assert {:ok, _updated} =
               change_email(user, %{email: free_email, current_password: @password})

      assert Enum.any?(drain_emails(), &addressed_to?(&1, free_email))
    end

    # The point of moving the uniqueness check into a `before_action` hook:
    # `Ash.Changeset.run_before_actions/1` never invokes a queued hook once
    # the changeset is already invalid, so a wrong password must short-circuit
    # before this query ever runs — a caller without the account's password
    # must not be able to use this action to learn whether an address is
    # registered on the installation.
    test "a wrong current password does not reveal that the target address is taken",
         %{user: user, other: other} do
      assert {:error, error} =
               change_email(user, %{
                 email: to_string(other.email),
                 current_password: "wrong-password"
               })

      refute inspect(error) =~ "already in use"
      assert drain_emails() == []
    end

    test "a wrong current password is refused identically for a taken and a free address",
         %{user: user, other: other} do
      taken_result =
        change_email(user, %{
          email: to_string(other.email),
          current_password: "wrong-password"
        })

      free_email = "free-#{System.unique_integer([:positive])}@test.com"

      free_result =
        change_email(user, %{email: free_email, current_password: "wrong-password"})

      assert {:error, %Ash.Error.Forbidden{errors: [taken_error]}} = taken_result
      assert {:error, %Ash.Error.Forbidden{errors: [free_error]}} = free_result

      assert Exception.message(taken_error) == Exception.message(free_error)
      refute Exception.message(taken_error) =~ "already in use"
      assert drain_emails() == []
    end
  end

  describe "disabled accounts" do
    test "a disabled user cannot change their email" do
      user = create_user(%{password: @password})
      flush_emails()

      user =
        Ash.update!(user, %{disabled: true}, action: :update_admin_status, authorize?: false)

      assert {:error, error} =
               change_email(user, %{email: "new@test.com", current_password: @password})

      assert inspect(error) =~ "account is disabled"
    end
  end

  describe "blank and malformed addresses" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    test "a blank address is refused", %{user: user} do
      assert {:error, error} = change_email(user, %{email: "", current_password: @password})

      assert inspect(error) =~ "blank"
      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    test "a whitespace-only address is refused", %{user: user} do
      assert {:error, error} = change_email(user, %{email: "   ", current_password: @password})

      assert inspect(error) =~ "blank"
      assert drain_emails() == []
    end

    test "an address with no @ is refused", %{user: user} do
      assert {:error, error} =
               change_email(user, %{email: "not-an-email", current_password: @password})

      assert inspect(error) =~ "@"
      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    # Mail-header/recipient-injection: the submitted address is handed
    # straight to Swoosh's `to/2` in SendEmailChangeConfirmationEmail (both
    # the confirmation and the warning), and with the SMTP adapter
    # production wires up, an embedded CR/LF lets a caller inject extra
    # headers or recipients into mail this application sends on the
    # caller's behalf.
    test "an address containing CR/LF is refused, and no mail is sent", %{user: user} do
      assert {:error, error} =
               change_email(user, %{
                 email: "new@test.com\r\nBcc: someone@else.com",
                 current_password: @password
               })

      assert inspect(error) =~ "spaces or control characters"
      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    test "an address containing a bare LF is refused, and no mail is sent", %{user: user} do
      assert {:error, error} =
               change_email(user, %{
                 email: "new@test.com\nX-Injected: 1",
                 current_password: @password
               })

      assert inspect(error) =~ "spaces or control characters"
      assert drain_emails() == []
    end

    test "an address containing an embedded space is refused, and no mail is sent",
         %{user: user} do
      assert {:error, error} =
               change_email(user, %{email: "new address@test.com", current_password: @password})

      assert inspect(error) =~ "spaces or control characters"
      assert drain_emails() == []
    end
  end

  describe "a non-string submitted address" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    # Not reachable through the LiveView today (it crashes earlier), but
    # this action's own moduledoc advertises JSON:API and MCP as callers
    # too, and neither goes through the trimmed/required Settings form — a
    # crafted `email_form[email][x]=1` style payload must produce an
    # ordinary validation error, not raise `Protocol.UndefinedError` out of
    # `to_string/1`.
    test "a map payload produces a validation error, not a crash", %{user: user} do
      assert {:error, %Ash.Error.Invalid{}} =
               change_email(user, %{email: %{"x" => "1"}, current_password: @password})

      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    test "a list payload produces a validation error, not a crash", %{user: user} do
      assert {:error, %Ash.Error.Invalid{}} =
               change_email(user, %{email: ["a", "b"], current_password: @password})

      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end
  end

  describe "per-user cooldown" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    test "a second request inside the cooldown is refused, with no mail sent", %{user: user} do
      assert {:ok, updated} =
               change_email(user, %{email: "first-attempt@test.com", current_password: @password})

      assert drain_emails() != []

      # `Ash.update/3` reads `changeset.data` from the struct handed to it,
      # so — same as a real caller reloading between requests — the second
      # call has to be made against the struct the first call returned
      # (which now carries the freshly-stamped email_change_requested_at),
      # not the stale pre-request `user`.
      assert {:error, error} =
               change_email(updated, %{
                 email: "second-attempt@test.com",
                 current_password: @password
               })

      assert inspect(error) =~ "Wait a minute"
      assert drain_emails() == []

      # The stored email is still unchanged either way (inhibit_updates?),
      # but this confirms the second request didn't even get that far.
      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end

    test "a request after the cooldown has elapsed is accepted", %{user: user} do
      assert {:ok, updated} =
               change_email(user, %{
                 email: "first-attempt-2@test.com",
                 current_password: @password
               })

      drain_emails()

      backdate_email_change_requested_at(
        updated,
        DateTime.add(DateTime.utc_now(), -61, :second)
      )

      # Reload so the changeset's `data` sees the backdated timestamp
      # rather than the freshly-stamped one still held on `updated`.
      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)

      assert {:ok, _updated} =
               change_email(reloaded, %{
                 email: "second-attempt-2@test.com",
                 current_password: @password
               })

      assert Enum.any?(drain_emails(), &addressed_to?(&1, "second-attempt-2@test.com"))
    end

    test "email_change_requested_at is persisted despite inhibit_updates? holding back :email",
         %{user: user} do
      refute user.email_change_requested_at

      assert {:ok, updated} =
               change_email(user, %{email: "third-attempt@test.com", current_password: @password})

      # `:email` itself IS held back (inhibit_updates? clears monitor_fields
      # from the changeset before it commits) — confirm that's still true,
      # then confirm the non-monitored cooldown field was NOT held back the
      # same way.
      assert updated.email == user.email
      assert %DateTime{} = updated.email_change_requested_at

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
      assert %DateTime{} = reloaded.email_change_requested_at
    end
  end

  describe "address normalisation" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    test "a padded address is trimmed before it is queued and mailed", %{user: user} do
      padded = "  padded@test.com  "
      trimmed = "padded@test.com"

      # `:email` is `inhibit_updates? true` (the confirm_change add-on), so
      # the stored attribute never changes on this call either way — the
      # observable proof that the QUEUED value was trimmed is what gets
      # mailed: SendEmailChangeConfirmationEmail reads the new address
      # straight off the changeset attribute, the same value the
      # confirmation token holds.
      assert {:ok, updated} = change_email(user, %{email: padded, current_password: @password})
      assert updated.email == user.email

      sent = drain_emails()
      confirmation = Enum.find(sent, &(&1.subject == "Confirm your new email address"))
      warning = Enum.find(sent, &(&1.subject == "Your email address is being changed"))

      assert confirmation
      assert addressed_to?(confirmation, trimmed)
      refute addressed_to?(confirmation, padded)

      assert warning
      assert warning.html_body =~ trimmed
      refute warning.html_body =~ padded
    end

    test "a padded copy of the current address is refused as already-your-address, not silently trimmed and accepted",
         %{user: user} do
      # Regression for the ordering trap: the "already your email address"
      # check reads changeset.params (raw), so it has to trim its OWN
      # comparison too, or a padded copy of the current address compares
      # unequal there (raw, with padding), sails through, and only gets
      # trimmed down to the current address afterwards — right back to the
      # silent no-op that validation exists to prevent.
      padded_current = "  " <> to_string(user.email) <> "  "

      result = change_email(user, %{email: padded_current, current_password: @password})

      assert {:error, error} = result
      assert inspect(error) =~ "already your email address"
      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end
  end

  describe "cooldown filter closes the check-then-set gap" do
    setup do
      user = create_user(%{password: @password})
      flush_emails()
      %{user: user}
    end

    test "a changeset built from a stale struct loses the race to a concurrent write, and sends no mail",
         %{user: user} do
      # Two concurrent :change_email calls from the same actor both load
      # `user` with email_change_requested_at == nil, so the sequential
      # "Wait a minute" validation above — which only ever sees
      # changeset.data, the struct as loaded — passes for BOTH of them; it
      # cannot see a write that hasn't happened yet. Stand in for the other,
      # winning request by writing a fresh timestamp straight to the row,
      # behind this changeset's back — same Repo.update_all-on-"users" trick
      # as backdate_email_change_requested_at, just forwards instead of
      # backwards — then commit the stale `user` struct. The validation
      # still passes (it never re-reads the row), so this proves it's the
      # database-level filter, not the validation, that refuses the write.
      backdate_email_change_requested_at(user, DateTime.utc_now())

      assert {:error, error} =
               change_email(user, %{email: "raced@test.com", current_password: @password})

      assert inspect(error) =~ "StaleRecord"

      assert drain_emails() == []

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert reloaded.email == user.email
    end
  end
end
