defmodule Alternera.Accounts.User do
  @moduledoc """
  User resource for authentication and account management.
  """
  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAuthentication, AshJsonApi.Resource]

  require Logger

  alias Alternera.Accounts.UserTenantMembership

  authentication do
    add_ons do
      log_out_everywhere do
        # NOT true: this option can never actually fire on this resource.
        # It installs a change guarded by `where: [{Changing,
        # field: :hashed_password, touching?: true}]`, evaluated
        # SYNCHRONOUSLY while the changeset is built — but
        # `AshAuthentication.Strategy.Password.HashPasswordChange`'s
        # non-atomic path only stages `hashed_password` inside a deferred
        # `before_action` hook, so that `where:` clause always sees "not
        # changing" and the add-on's change is skipped (confirmed directly:
        # a token survived a real `:change_password` call under
        # `apply_on_password_change? true`). Revocation is handled instead
        # by `Changes.RevokeTokensOnPasswordChange` below, a resource-level
        # global change with its own `before_action` hook placed correctly
        # relative to `HashPasswordChange` and to
        # `AshAuthentication.GenerateTokenChange` — see its moduledoc.
        # Left `false` rather than `true`-but-inert so a future
        # ash_authentication release that fixes the timing gap cannot make
        # this fire a SECOND, redundant revocation alongside ours.
        apply_on_password_change? false
      end

      confirmation :confirm_new_user do
        monitor_fields [:email]
        confirm_on_create? true
        confirm_on_update? false
        require_interaction? true
        confirmed_at_field :confirmed_at
        # A guest's login is made by an invitation the admin sends to the
        # address, and opening it proves the address: `:create_guest` is
        # confirmed at once, and so is a sign-in with the invitation or a
        # link by mail.
        auto_confirm_actions [
          :reset_password_with_token,
          :create_guest,
          :sign_in_with_magic_link,
          :sign_in_with_invitation
        ]

        sender Alternera.Accounts.User.Senders.SendNewUserConfirmationEmail
      end

      # Self-service email change (the :change_email action below).
      # confirm_on_update? true + inhibit_updates? true means the new
      # address is held in the confirmation token, not written to the
      # `email` attribute, until the user clicks the link — the stored
      # login email is unchanged in the meantime. confirm_on_create? stays
      # false so this add-on never fires for :confirm_new_user's territory
      # (new-user registration); the two run independently per action type.
      #
      # AshAuthentication attaches this add-on's hook to EVERY :create/:update
      # action on the resource, not just :change_email — it can only tell
      # actions apart by whether `email` is changing. Two other update
      # actions legitimately write `email` directly and must keep doing so
      # immediately, unconfirmed, exactly as before this add-on existed:
      # `:claim_initial_setup` (PRO first-run setup choosing the login email)
      # and the primary `:update` (the admin user-detail page editing a
      # profile — another user's, or the signed-in super admin's own, which
      # is the route that works where no mail server is configured and
      # `:change_email`'s link can never be delivered). Both are listed in
      # `auto_confirm_actions` so this
      # add-on applies `email` changes from them at once instead of inhibiting
      # them — only `:change_email` goes through the hold-for-confirmation
      # path.
      #
      # `auto_confirm_actions` stamps `confirmed_at_field` UNCONDITIONALLY on
      # every run of a listed action — even one that never touches `email`
      # (e.g. an admin editing only a user's :name via :update). Sharing
      # `confirmed_at` with confirm_new_user would therefore flip that
      # user's Confirmed/Pending badge, hide the "resend confirmation"
      # affordance, and change the wording of their next password-reset
      # email (see user_show_live.ex, admin/users_tab.html.heex,
      # tenant_show/members_tab.html.heex, send_password_reset_email.ex) —
      # all for a user who never confirmed anything. `confirmed_at_field` is
      # therefore its own attribute, `email_change_confirmed_at`, which
      # nothing else reads: it is pure bookkeeping for this add-on. The
      # actual email application is driven by `inhibit_updates?` and the
      # confirmation token, not by this field.
      confirmation :confirm_change do
        monitor_fields [:email]
        confirm_on_create? false
        confirm_on_update? true
        inhibit_updates? true
        require_interaction? true
        confirmed_at_field :email_change_confirmed_at
        auto_confirm_actions [:claim_initial_setup, :update]
        # confirm_new_user leaves this unset, so its generated action is
        # named :confirm (the DSL default) — this add-on must pick a
        # different name or the two collide on one action.
        confirm_action_name :confirm_change
        sender Alternera.Accounts.User.Senders.SendEmailChangeConfirmationEmail
      end
    end

    tokens do
      enabled? true
      token_resource Alternera.Accounts.Token
      signing_secret Alternera.Secrets
      store_all_tokens? true
      require_token_presence_for_authentication? true
    end

    strategies do
      password :password do
        identity_field :email
        # The test suite hashes each distinct password once
        # (`Alternera.Test.MemoHashProvider`); bcrypt everywhere else.
        hash_provider Application.compile_env(
                        :alternera,
                        :user_hash_provider,
                        AshAuthentication.BcryptProvider
                      )

        registration_enabled? false
        # Hand the one-time sign-in token to the token exchange in a POST body.
        # The default GET puts it in the URL, where browser history and request
        # logs keep it (CVE-2026-81632).
        sign_in_token_via_post? true

        resettable do
          sender Alternera.Accounts.User.Senders.SendPasswordResetEmail
          # these configurations will be the default in a future release
          password_reset_action_name :reset_password_with_token
          request_password_reset_action_name :request_password_reset_token
        end
      end

      # A link by mail, for guests (plan 072 phase 9). It works once, for 15
      # minutes, and asks for a click before it signs in, so a mail scanner
      # that opens links does not use it up. Only a guest whose login signs
      # in this way is sent one (`Senders.SendSignInLink`); there is no
      # registration through it.
      magic_link :magic_link do
        identity_field :email
        token_lifetime {15, :minutes}
        require_interaction? true
        registration_enabled? false
        single_use_token? true
        sender Alternera.Accounts.User.Senders.SendSignInLink
      end

      # A guest's invitation (plan 072 phase 9): the same kind of token as
      # the link by mail, made, stored, expired and revoked by
      # AshAuthentication, but good for seven days. Only
      # `Accounts.GuestLogins` makes one, with `request_token_for/2`, and
      # mails it itself; the welcome page checks it without using it up
      # (`Jwt.verify/2`), so a mail scanner that opens the link changes
      # nothing, and its form posts it to this strategy's sign-in route,
      # which uses it once. Withdrawn or sent again, the old one is revoked
      # by its jti. The request route has nothing to send:
      # `Senders.InvitationRequested` drops it.
      magic_link :invitation do
        identity_field :email
        token_lifetime {7, :days}
        require_interaction? true
        registration_enabled? false
        single_use_token? true
        sender Alternera.Accounts.User.Senders.InvitationRequested
      end

      api_key :api_key do
        api_key_relationship :valid_api_keys
        api_key_hash_attribute :api_key_hash
      end
    end
  end

  postgres do
    table "users"
    repo Alternera.Repo
  end

  json_api do
    type "user"

    routes do
      base "/users"
      index :api_read, route: "/search"
    end

    default_fields [
      :id,
      :email,
      :name,
      :is_super_admin,
      :disabled,
      :last_signed_in_at,
      :inserted_at
    ]
  end

  # :change_email is the only action on this resource that mails an address
  # the caller supplies rather than the account's own stored address (every
  # other outbound-mail flow — request_password_reset_token,
  # confirm_new_user — only ever mails the account's OWN email). Without a
  # throttle, one valid session plus the account password could trigger two
  # emails (confirmation to the new address, warning to the old) to any
  # recipient, as often as the caller likes, from the installation's sender
  # identity. 60 seconds is long enough to make bulk-sending pointless, and
  # short enough that correcting a typo right after submitting isn't
  # painful.
  @email_change_cooldown_seconds 60

  # Three validations on :change_email (below) read the raw submitted
  # address straight from changeset.params rather than get_attribute/2 —
  # each has its own comment explaining why (the :ci_string case-drop).
  # Reading changeset.params means Ash's argument casting has not run yet,
  # so the value can be anything a caller managed to submit: not just a
  # string, but a map or list from a crafted `email_form[email][x]=1`
  # payload. Piping that straight into `to_string/1`, as all three used to,
  # raises `Protocol.UndefinedError` for a map or list — not reachable
  # through the Settings LiveView today, but this action's own moduledoc
  # advertises JSON:API and MCP as callers too, and neither goes through
  # that form. Centralising the read+normalise here, in the same
  # is_binary/%Ash.CiString{} shape
  # `Preparations.FreeModeAdminSignIn.normalized_identity/1` already uses
  # for exactly this reason, means a non-string payload becomes an
  # ordinary validation error in one place instead of an exception in
  # three.
  #
  # Returns `:not_submitted` when no value was submitted at all (each
  # caller treats that as nothing to check — email is accepted but not
  # required to be present in every changeset that reaches these
  # validations), `{:ok, trimmed}` for a usable string, or `{:error, ...}`
  # for anything else.
  defp submitted_email(changeset) do
    case Map.get(changeset.params, "email", Map.get(changeset.params, :email)) do
      nil ->
        :not_submitted

      %Ash.CiString{} = value ->
        {:ok, value |> to_string() |> String.trim()}

      value when is_binary(value) ->
        {:ok, String.trim(value)}

      _other ->
        Logger.warning(
          "Refused email change for user #{changeset.data.id}: submitted address was not a string"
        )

        {:error, field: :email, message: "is invalid"}
    end
  end

  # No valid unquoted email address contains a control character or
  # whitespace, so refusing both here stays well short of full RFC 5322
  # format validation (see the comment on the validation that calls this)
  # while closing a mail-header/recipient-injection vector: the submitted
  # address is handed straight to Swoosh's `to/2` in
  # SendEmailChangeConfirmationEmail (both the confirmation and the
  # warning), and with the SMTP adapter production wires up, an address
  # like "x@y\r\nBcc: someone@else.com" lets a caller inject extra headers
  # or recipients into mail this application sends on their behalf. Do not
  # relax this to "just strip CR/LF" — any control character or embedded
  # whitespace is refused outright, not sanitised, since a sanitised
  # address is not the one the caller asked to send to.
  defp contains_control_char_or_whitespace?(string) do
    String.match?(string, ~r/[\x00-\x1F\x7F]/) or String.match?(string, ~r/\s/u)
  end

  actions do
    defaults [:read, :create, :destroy]

    read :get_by_subject do
      description "Get a user by the subject claim in a JWT"
      argument :subject, :string, allow_nil?: false
      get? true

      # This is the per-request session/bearer lookup: filtering disabled
      # users here ends their existing sessions on the next request.
      prepare Alternera.Accounts.Preparations.RejectDisabledUsers
      prepare AshAuthentication.Preparations.FilterBySubject
    end

    update :change_password do
      # Use this action to allow users to change their password by providing
      # their current password and a new password.

      require_atomic? false
      accept []
      argument :current_password, :string, sensitive?: true, allow_nil?: false

      argument :password, :string,
        sensitive?: true,
        allow_nil?: false,
        constraints: [min_length: 8]

      argument :password_confirmation, :string, sensitive?: true, allow_nil?: false

      validate confirm(:password, :password_confirmation)

      # Consistent with the auth-path filters: a disabled account cannot
      # change its password either (reachable e.g. from a still-mounted
      # change-password page, whose on_mount skips the kill broadcast).
      validate fn changeset, _context ->
        if changeset.data.disabled == true do
          Logger.warning("Refused password change for disabled user #{changeset.data.id}")
          {:error, message: "this account is disabled"}
        else
          :ok
        end
      end

      validate Alternera.Accounts.Validations.CurrentPassword

      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}

      # The user picked this password themselves — the forced-change gate
      # (bootstrap/console-reset passwords) no longer applies.
      change set_attribute(:must_change_password, false)
      change Alternera.Accounts.Changes.BroadcastSessionsRevoked
    end

    update :change_email do
      description """
      Self-service email change: requires the current password, same as
      :change_password. The `confirm_change` add-on (inhibit_updates? true)
      holds the new address in the confirmation token and clears it from
      this changeset before it is applied — the stored `email` is
      unchanged until the user clicks the confirmation link mailed to the
      NEW address. With email off there is no link: only a super admin may
      use it, and it applies at once. Contract for the Settings UI: `Ash.update(user, %{email:
      ..., current_password: ...}, action: :change_email, actor: user)`.
      """

      require_atomic? false
      accept [:email]
      argument :current_password, :string, sensitive?: true, allow_nil?: false

      # Consistent with :change_password: a disabled account cannot change
      # its email either.
      validate fn changeset, _context ->
        if changeset.data.disabled == true do
          Logger.warning("Refused email change for disabled user #{changeset.data.id}")
          {:error, message: "this account is disabled"}
        else
          :ok
        end
      end

      # Without mail nobody can prove that they read the new address, and an
      # address is what an account is found by (an invitation, a membership
      # added by address). Only a super admin, who may write any address
      # through `:update`, takes one unproven.
      validate fn changeset, _context ->
        # Without the feature the action is refused as such, by its policy.
        if changeset.data.is_super_admin or Alternera.SystemSettings.email_enabled?() or
             not Alternera.Licensing.feature_enabled?(:multi_user) do
          :ok
        else
          Logger.warning(
            "Refused email change for user #{changeset.data.id}: mail is off, so the address cannot be confirmed"
          )

          {:error,
           field: :email,
           message:
             "cannot be confirmed: this installation sends no mail. A super admin can change it for you"}
        end
      end

      # `:email` is `allow_nil? false`, but that does not reject an empty
      # string: "" can never equal the current stored value, so it sails
      # through the "already your email address" check below, then through
      # the password validation, and reaches
      # Ash.Changeset.change_attribute(:email, "") — which SendEmailChange-
      # ConfirmationEmail.send/3 then tries to mail. This action is also the
      # one path that turns caller-supplied input into a login identity
      # (JSON:API and MCP can reach it, not just the trimmed/required
      # Settings form), so also refuse a value with no "@" — deliberately
      # not real email-format validation, which rejects valid exotic
      # addresses; just enough to keep an address that cannot receive mail
      # from becoming a login. Also refuse any control character or
      # embedded whitespace — see `contains_control_char_or_whitespace?/1`
      # for why. Same raw-params reasoning as the check below: for a
      # `:ci_string`, Ash drops a case-only-equal change before validations
      # run, so `get_attribute/2` can't be trusted here either — see
      # `submitted_email/1`.
      validate fn changeset, _context ->
        case submitted_email(changeset) do
          :not_submitted ->
            :ok

          {:error, _} = error ->
            error

          {:ok, trimmed} ->
            cond do
              trimmed == "" ->
                Logger.warning(
                  "Refused email change for user #{changeset.data.id}: blank address"
                )

                {:error, field: :email, message: "can't be blank"}

              contains_control_char_or_whitespace?(trimmed) ->
                Logger.warning(
                  "Refused email change for user #{changeset.data.id}: address contains a control character or whitespace"
                )

                {:error, field: :email, message: "must not contain spaces or control characters"}

              not String.contains?(trimmed, "@") ->
                Logger.warning(
                  "Refused email change for user #{changeset.data.id}: address has no @"
                )

                {:error, field: :email, message: "must contain @"}

              true ->
                :ok
            end
        end
      end

      # `:email` is `:ci_string`, and Ash.Changeset.change_attribute/3 treats
      # a case-only-different value as NO change at all (Ash.Type.equal?/3
      # is case-insensitive for ci_string, so the attribute change is
      # dropped from the changeset before any validation runs). Without this
      # check, submitting the current address — including with different
      # casing — makes :change_email a silent no-op: it returns `{:ok,
      # user}` with the record untouched, the confirm_change add-on never
      # fires (nothing is "changing" for it to monitor), and no mail goes
      # out at all, while the Settings UI still reports a confirmation link
      # was sent. Compare the RAW submitted value from changeset.params
      # (before that dropping happens) against the current stored address,
      # rather than relying on changing_attribute?/2 or get_attribute/2 —
      # both already see the post-drop changeset and would miss this.
      #
      # Trim before comparing, same as the blank/@ check above: the
      # normalisation change below trims the ATTRIBUTE that eventually gets
      # stored, but this check still reads changeset.params (it has to, for
      # the ci_string-drop reason above, via `submitted_email/1`), so a
      # padded copy of the current address — e.g. "  current@test.com  " —
      # would otherwise compare unequal here (raw, with padding) and sail
      # through, only to be trimmed down to the current address afterwards.
      # Trimming both sides of this comparison is what makes it catch that
      # case instead of silently reintroducing the no-op this validation
      # exists to prevent.
      validate fn changeset, _context ->
        case submitted_email(changeset) do
          :not_submitted ->
            :ok

          {:error, _} = error ->
            error

          {:ok, trimmed} ->
            current = changeset.data.email

            if String.downcase(trimmed) ==
                 current |> to_string() |> String.trim() |> String.downcase() do
              Logger.warning(
                "Refused email change for user #{changeset.data.id}: submitted address matches the current one"
              )

              {:error, field: :email, message: "This is already your email address"}
            else
              :ok
            end
        end
      end

      # A submitted address that already belongs to a DIFFERENT account would
      # otherwise sail through every check above, get the same "Confirmation
      # link sent…" response as a genuine change, and only surface the
      # conflict days later when the confirmation link is clicked and
      # `:confirm_change` trips the `unique_email` identity — a confusing
      # failure on an action the requester is no longer present for.
      # Refuse it up front instead.
      #
      # This is a BETTER ERROR, not a guarantee: two users can request the
      # same free address concurrently, both pass this check before either
      # one commits, and the second to confirm still fails on
      # `unique_email` at that point. That residual race is acceptable —
      # the identity remains the real enforcement; this only improves the
      # common, non-concurrent case with a message the requester can act
      # on immediately.
      #
      # Reads the RAW submitted value from changeset.params and trims it,
      # same as the checks above and for the same reason: for a
      # `:ci_string`, Ash drops a case-only-equal change before validations
      # run, so `get_attribute/2` can't be trusted here (via
      # `submitted_email/1`), and this must compare against the same
      # trimmed value the `change` below will actually store. The match is
      # case-insensitive (`email` is a `:ci_string`, matching
      # `unique_email`), and excludes the actor's own row so resubmitting
      # your own address — in any casing or with padding — is left to the
      # "already your email address" check above to report, not
      # double-reported here.
      #
      # `authorize?: false`: this is an existence check for validation, not
      # a read of another user's data — the actor legitimately cannot read
      # users outside their own tenants, but this needs a yes/no answer
      # across the whole installation. That does mean this reveals whether
      # an address is registered on this installation at all (a
      # user-enumeration surface).
      #
      # This runs in a `before_action` hook, not an ordinary `validate`, so
      # that the password gate is real: `Ash.Changeset.run_before_actions/1`
      # bails out (`%{valid?: false} = changeset -> changeset`) without
      # invoking any queued hook once the changeset is already invalid, and
      # that check happens once, after every `validate` on this action —
      # including the `CurrentPassword` below — has run, regardless of
      # where in this DSL block each one is declared. So a caller who gets
      # the current password wrong never reaches this query at all: a
      # wrong-password request for an address that IS taken and one for an
      # address that is free come back with the same error list. Registration
      # is disabled (registration_enabled? false above), and the cooldown
      # validation below still caps this to one accepted request a minute
      # per client, capping how fast a correct password could be used to
      # probe addresses this way. The residual race is still there:
      # two callers can request the same free address concurrently, both
      # pass this check before either commits, and the second to confirm
      # still fails on `unique_email` at that point — that is acceptable,
      # the identity remains the real enforcement, this only improves the
      # common, non-concurrent case with a message the requester can act on
      # immediately.
      change fn changeset, _context ->
        Ash.Changeset.before_action(changeset, fn changeset ->
          case submitted_email(changeset) do
            :not_submitted ->
              changeset

            {:error, error} ->
              Ash.Changeset.add_error(changeset, error)

            {:ok, trimmed} ->
              actor_id = changeset.data.id

              require Ash.Query

              taken? =
                __MODULE__
                |> Ash.Query.filter(email == ^trimmed and id != ^actor_id)
                |> Ash.exists?(authorize?: false)

              if taken? do
                Logger.warning(
                  "Refused email change for user #{changeset.data.id}: submitted address already belongs to another account"
                )

                Ash.Changeset.add_error(changeset,
                  field: :email,
                  message: "That address is already in use"
                )
              else
                changeset
              end
          end
        end)
      end

      # Store the address the way it will have to be typed back in to sign
      # in with, not whatever whitespace the caller happened to send.
      # `accept [:email]` has already put the raw submitted string on the
      # changeset by the time this runs; the only caller that trims today is
      # the Settings UI (security_tab.ex), client-side — this action's own
      # moduledoc advertises JSON:API and MCP as callers too, and neither
      # trims. Left alone, a padded address (`"  user@test.com  "`) passes
      # every check above, gets mailed and stored verbatim, and locks the
      # user out the moment they type their address back in without the
      # padding — the same class of bug this action exists to prevent.
      # `Ash.Changeset.change_attribute/3` is safe to call again here even
      # though `accept` already called it: it only special-cases a
      # case-only-equal value for `:ci_string` (see the comment above), and
      # trimming whitespace is not that.
      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :email) do
          nil ->
            changeset

          value ->
            Ash.Changeset.change_attribute(
              changeset,
              :email,
              value |> to_string() |> String.trim()
            )
        end
      end

      validate Alternera.Accounts.Validations.CurrentPassword

      # Throttle: see @email_change_cooldown_seconds above for why this
      # action in particular needs one. changeset.data is the record as
      # loaded, so this reads the timestamp from the PREVIOUS accepted
      # request, never the one this changeset is about to make. This is the
      # friendly layer: it produces the "Wait a minute…" message for the
      # ordinary sequential case, but on its own it is check-then-set — two
      # concurrent :change_email calls from the same actor both load the
      # same stale timestamp, both pass this check, and both commit, each
      # sending its own pair of emails. The `change` below closes that gap
      # at the database level; this validation stays because the filter's
      # failure (StaleRecord) has no per-field message of its own.
      validate fn changeset, _context ->
        case changeset.data.email_change_requested_at do
          nil ->
            :ok

          last_requested_at ->
            elapsed_seconds = DateTime.diff(DateTime.utc_now(), last_requested_at, :second)

            if elapsed_seconds >= @email_change_cooldown_seconds do
              :ok
            else
              Logger.warning(
                "Refused email change for user #{changeset.data.id}: requested again #{elapsed_seconds}s after the previous request (cooldown #{@email_change_cooldown_seconds}s)"
              )

              {:error, message: "Wait a minute before requesting another email change"}
            end
        end
      end

      # The backstop for the validation above: make the throttle true under
      # concurrency, not just in sequence. Same pattern as
      # `:claim_initial_setup`'s `setup_pending == true` filter — the
      # validation above only ever sees the loaded struct, so a second
      # concurrent request racing the first one in also reads the stale
      # `nil`/old timestamp and passes it; conditioning the UPDATE itself on
      # the row still being outside the cooldown at commit time means only
      # one of the two racing writes can match. The loser gets zero rows
      # affected, which Ash surfaces as `Ash.Error.Changes.StaleRecord` (an
      # ordinary `{:error, %Ash.Error.Invalid{}}`, not a crash) — the same
      # error shape callers already handle for any other failed update.
      change fn changeset, _context ->
        require Ash.Expr
        cutoff = DateTime.add(DateTime.utc_now(), -@email_change_cooldown_seconds, :second)

        Ash.Changeset.filter(
          changeset,
          Ash.Expr.expr(is_nil(email_change_requested_at) or email_change_requested_at < ^cutoff)
        )
      end

      # Stamped on every ACCEPTED request (i.e. only once every validation
      # above has passed — an invalid changeset never commits, so a refused
      # attempt never starts the cooldown). `email_change_requested_at` is
      # not one of the confirm_change add-on's monitor_fields, so
      # inhibit_updates? does not clear it the way it clears `:email` —
      # this write reaches the database even though the email change itself
      # is held for confirmation.
      change set_attribute(:email_change_requested_at, &DateTime.utc_now/0)
    end

    update :claim_initial_setup do
      description """
      One-shot first-run setup: sets the bootstrap admin's password on the
      first visit to the web UI. Only valid while setup_pending is true —
      the validation below makes a second claim impossible. Invoked with
      `authorize?: false` from SetupLive (the caller is unauthenticated by
      design; the flag is the gate). See docs/FREE_MODE.md.
      """

      require_atomic? false
      accept []

      argument :password, :string,
        sensitive?: true,
        allow_nil?: false,
        constraints: [min_length: 8]

      argument :password_confirmation, :string, sensitive?: true, allow_nil?: false

      argument :email, :ci_string do
        description """
        Optional login email. PRO setup lets the operator replace the seeded
        placeholder address; Free mode doesn't send it (the login there is
        the fixed username "admin", independent of the stored email).
        """

        allow_nil? true
      end

      validate confirm(:password, :password_confirmation)

      validate fn changeset, _context ->
        if changeset.data.setup_pending do
          :ok
        else
          Logger.warning("Refused claim_initial_setup: installation is already set up")
          {:error, message: "this installation is already set up"}
        end
      end

      change fn changeset, _context ->
        case Ash.Changeset.get_argument(changeset, :email) do
          nil ->
            changeset

          email ->
            case email |> to_string() |> String.trim() do
              "" -> changeset
              value -> Ash.Changeset.change_attribute(changeset, :email, value)
            end
        end
      end

      # One-shot at the database level too: the validation above reads the
      # loaded struct (TOCTOU under concurrent claims), so the UPDATE itself
      # is conditional on setup_pending still being true — a racing second
      # claim fails with a stale-record error instead of overwriting the
      # winner's password.
      change fn changeset, _context ->
        require Ash.Expr
        Ash.Changeset.filter(changeset, Ash.Expr.expr(setup_pending == true))
      end

      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}
      change set_attribute(:setup_pending, false)
      change set_attribute(:must_change_password, false)
    end

    update :console_reset_password do
      description """
      Reset a user's password from the server console (mix task, remote rpc or
      release eval) — see `Alternera.Admin.reset_admin_password/0`.
      Called with `authorize?: false` and NO actor from operator-run code.
      Console-only is enforced, not just documented: the validation below
      refuses any invocation that carries an actor, so the super-admin and
      system-actor policy bypasses cannot reach it through AshAdmin or any
      other actor-carrying surface. It is also not exposed via JSON:API or
      MCP. The log_out_everywhere add-on revokes all of the user's
      tokens on this change, like any other password change.
      """

      require_atomic? false
      accept []

      argument :password, :string,
        sensitive?: true,
        allow_nil?: false,
        constraints: [min_length: 8]

      validate fn _changeset, context ->
        if is_nil(context.actor) do
          :ok
        else
          Logger.warning("Refused console_reset_password invoked with an actor — console-only")
          {:error, message: "this action can only be run from the server console"}
        end
      end

      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}

      # The new password was printed to stdout (possibly captured by log
      # shipping) — force the user to replace it at next sign-in. A printed
      # password also supersedes an unclaimed first-run setup window.
      change set_attribute(:must_change_password, true)
      change set_attribute(:setup_pending, false)
      change Alternera.Accounts.Changes.BroadcastSessionsRevoked
      # A cached API key would keep working for up to api_key_cache_ttl_ms; the
      # password-change gate on /api and /mcp must hold from the next request.
      change {Alternera.Accounts.Changes.InvalidateApiKeyCache, field: :id}
    end

    update :admin_set_password do
      description """
      Sets another user's password — a super admin uses this from the user
      detail page when the target has no other way to recover access, most
      importantly when email is disabled
      (`Alternera.SystemSettings.email_enabled?/0` false, which silently
      drops both the self-service reset request and its confirmation mail,
      leaving `:console_reset_password` — server-console only — as the only
      other path). NOT gated on email being off: it is available whenever
      the `:multi_user` licensing feature is on, since a super admin may
      prefer it over emailing a reset link either way.

      Contract: `Ash.update(target_user, %{password: ..., password_confirmation:
      ...}, action: :admin_set_password, actor: current_user)`.

      Belt-and-braces authorization, split across two layers because of an
      Ash ordering constraint (`Ash.Actions.Update.do_run/4`'s `with` chain
      finalizes and VALIDATES the changeset before it ever calls
      `authorize/2` — a validation that unconditionally rejects every
      non-super-admin actor would therefore always win with
      `Ash.Error.Invalid` and the policy below would never even run,
      masking `Ash.Error.Forbidden`; confirmed empirically, not by reading
      the source alone):

        * The `policies` block below adds `policy action(:admin_set_password)
          do authorize_if {Alternera.Policies.SuperAdminCheck, []} end`
          — this is what makes a genuine non-super-admin actor (a real
          `%User{}`, just not a super admin) get `Ash.Error.Forbidden`.
        * The validation below only refuses an actor that ISN'T a `%User{}`
          at all (`nil`, `Alternera.SystemActor`, …) — closing the gap
          the resource's `SystemActor` and `AshAuthenticationInteraction`
          policy BYPASSES would otherwise leave: a bypass that matches
          short-circuits every policy, the one above included, so the
          validation is the only thing that stops those. For an actor that
          IS a super admin, the validation also checks `:multi_user` (a
          deliberately different gate than `SuperAdminCheck`'s own
          `:super_admin_bypass`) and refuses the actor's own id as the
          target: self-service already exists (`:change_password`) and
          requires the current password, and this action must not become a
          way around that on a hijacked session. Not exposed via JSON:API or
          MCP — same stance as `:console_reset_password`.

      A disabled target is NOT refused (unlike `:change_password`, which is
      self-service and would be reachable from a still-mounted page on a
      disabled account): an admin may want to set a password before
      re-enabling someone, and sign-in itself is already blocked by the
      `disabled` flag regardless of the password.
      """

      require_atomic? false
      accept []

      argument :password, :string,
        sensitive?: true,
        allow_nil?: false,
        constraints: [min_length: 8]

      argument :password_confirmation, :string, sensitive?: true, allow_nil?: false

      validate confirm(:password, :password_confirmation)

      validate fn changeset, context ->
        case context.actor do
          # A real user record: whether they're allowed to call this action
          # AT ALL is the policy's job (SuperAdminCheck) — deliberately not
          # re-checked here, so a plain non-super-admin `%User{}` falls
          # through to `:ok` and lets Ash reach the policy, which then
          # returns Ash.Error.Forbidden. Only the checks a policy condition
          # can't express live here.
          %Alternera.Accounts.User{} = actor ->
            cond do
              actor.is_super_admin and not Alternera.Licensing.feature_enabled?(:multi_user) ->
                Logger.warning(
                  "Refused admin_set_password for target #{changeset.data.id}: " <>
                    "installation is not licensed for :multi_user"
                )

                {:error, message: "this action is not available on this installation"}

              actor.is_super_admin and actor.id == changeset.data.id ->
                Logger.warning(
                  "Refused admin_set_password: actor #{actor.id} attempted to set their " <>
                    "own password through this action"
                )

                {:error, message: "use Change Password to change your own password"}

              true ->
                :ok
            end

          other ->
            # Not a real user at all — the SystemActor and
            # AshAuthenticationInteraction policy BYPASSES would otherwise
            # let this straight through (a matching bypass short-circuits
            # every policy, including the one added for this action below).
            Logger.warning(
              "Refused admin_set_password for target #{changeset.data.id}: " <>
                "actor is not a real user (#{inspect(other)})"
            )

            {:error, message: "only a super admin can set another user's password"}
        end
      end

      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}

      # The admin knows the new password, so the target must replace it at
      # their next sign-in — same reasoning as :console_reset_password, and
      # enforced identically for every user, not only admins (see
      # `AlterneraWeb.LiveUserAuth`'s must_change_password gate and the
      # router's `require_password_changed` plug — neither is admin-specific).
      change set_attribute(:must_change_password, true)
      # A cached API key would keep working for up to api_key_cache_ttl_ms; the
      # password-change gate on /api and /mcp must hold from the next request.
      change {Alternera.Accounts.Changes.InvalidateApiKeyCache, field: :id}

      # A real, admin-chosen password supersedes any unclaimed first-run
      # setup window, same as :console_reset_password.
      change set_attribute(:setup_pending, false)

      # Token revocation is NOT declared here: the resource-level global
      # `Changes.RevokeTokensOnPasswordChange` (see the `changes do end`
      # block below) covers every :update action that changes
      # `hashed_password`, this one included.
      change Alternera.Accounts.Changes.BroadcastSessionsRevoked

      # Audit line: who set whose password, never the password itself.
      change fn changeset, context ->
        Ash.Changeset.after_action(changeset, fn _changeset, user ->
          Logger.info("Password set for user #{user.id} by super admin #{context.actor.id}")
          {:ok, user}
        end)
      end
    end

    update :update do
      description """
      The admin user-detail page's inline edit: a super admin setting another
      account's — or their own — name and login email. Listed in the
      confirmation add-on's `auto_confirm_actions`, so an `email` written here
      applies AT ONCE, unconfirmed: this is the out-of-band path for an
      installation whose mail does not arrive, where `:change_email`'s
      confirmation link is never delivered (with email switched off under
      Admin → Email, `:change_email` is a super admin's alone and applies at once). `:change_email` remains the self-service
      flow (current password + a link to the new address); this one is gated
      on super admin + `super_admin_bypass` instead.
      """

      primary? true
      accept [:name, :email]

      # The fn validations and the normalising change below cannot run
      # atomically.
      require_atomic? false

      # `:email` is `allow_nil? false`, which does NOT reject an empty string,
      # and `accept` applies no format rules at all. That was survivable while
      # this action could only ever be aimed at ANOTHER account — an admin who
      # broke someone else's login could fix it from the same page. It is not
      # survivable now that the page offers the same edit on your OWN account:
      # a blank address, or one with no mailbox behind it, is your login the
      # moment Save is pressed. Same three refusals, and the same reasoning,
      # as `:change_email` — see `contains_control_char_or_whitespace?/1` for
      # why whitespace and control characters are refused outright rather than
      # stripped. `submitted_email/1` reads `changeset.params` rather than
      # `get_attribute/2` because for a `:ci_string` Ash drops a
      # case-only-equal change before validations run.
      validate fn changeset, _context ->
        case submitted_email(changeset) do
          :not_submitted ->
            :ok

          {:error, _} = error ->
            error

          {:ok, trimmed} ->
            cond do
              trimmed == "" ->
                Logger.warning("Refused admin email edit for user #{changeset.data.id}: blank")
                {:error, field: :email, message: "can't be blank"}

              contains_control_char_or_whitespace?(trimmed) ->
                Logger.warning(
                  "Refused admin email edit for user #{changeset.data.id}: address contains a control character or whitespace"
                )

                {:error, field: :email, message: "must not contain spaces or control characters"}

              not String.contains?(trimmed, "@") ->
                Logger.warning(
                  "Refused admin email edit for user #{changeset.data.id}: address has no @"
                )

                {:error, field: :email, message: "must contain @"}

              true ->
                :ok
            end
        end
      end

      # Report a collision as a field error instead of letting the
      # `unique_email` identity surface as a bare constraint violation. Same
      # caveat as the equivalent check on `:change_email`: this is a better
      # error, not a guarantee — two concurrent writes can both pass it and
      # the identity is still the real enforcement. `authorize?: false`
      # because this needs a yes/no across the whole installation, and the
      # caller here is already a super admin with the bypass.
      validate fn changeset, _context ->
        case submitted_email(changeset) do
          :not_submitted ->
            :ok

          {:error, _} = error ->
            error

          {:ok, trimmed} ->
            require Ash.Query

            own_id = changeset.data.id

            taken? =
              __MODULE__
              |> Ash.Query.filter(email == ^trimmed and id != ^own_id)
              |> Ash.exists?(authorize?: false)

            if taken? do
              Logger.warning(
                "Refused admin email edit for user #{own_id}: address already belongs to another account"
              )

              {:error, field: :email, message: "That address is already in use"}
            else
              :ok
            end
        end
      end

      # Store the address the way it has to be typed back in to sign in with.
      # The admin form does not trim, and a padded address would be stored
      # verbatim and then fail to match at the sign-in box.
      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :email) do
          nil ->
            changeset

          value ->
            Ash.Changeset.change_attribute(
              changeset,
              :email,
              value |> to_string() |> String.trim()
            )
        end
      end
    end

    update :update_preferences do
      accept [:timezone, :auto_pause_on_expand, :pause_on_focus_lost, :default_editor_layout]
      # Disable atomic updates to ensure expr-based policy authorization works correctly
      require_atomic? false

      validate one_of(:default_editor_layout, ["horizontal", "vertical", "parallel", "text"]) do
        where present(:default_editor_layout)
      end
    end

    # The user's own assistant choices (spec 057): the sidebar's state and
    # the backend new conversations start on. Only the user's own form and
    # the sidebar write these. The coding agent's folders are the
    # installation's (`Assistant.Folders`), not a user's.
    update :update_assistant_preferences do
      accept [
        :assistant_sidebar_open,
        :assistant_new_conversation_at,
        :assistant_show_tools,
        :assistant_backend,
        :pipeline_suggestions,
        :assistant_auto_approve
      ]

      require_atomic? false

      # Which card tools run without asking: the assistant may not widen
      # what it may do unasked (`Assistant.AutoApprove`).
      validate {Alternera.Assistant.Validations.NotByAssistant, fields: [:assistant_auto_approve]}

      validate one_of(:assistant_backend, ["claude_code", "anthropic_api", "openai_api"]) do
        where present(:assistant_backend)
      end
    end

    update :update_admin_status do
      accept [:is_super_admin, :disabled]

      # The installation's decision: a guest invitation never undoes it.
      change set_attribute(:guest_disabled, false)

      # Disabling a user, or changing their super-admin status, must take effect
      # on the next request rather than after api_key_cache_ttl_ms.
      change {Alternera.Accounts.Changes.InvalidateApiKeyCache, field: :id}

      # Disabling also revokes every stored token, so pre-disable sessions
      # stay dead even if the account is later re-enabled.
      change Alternera.Accounts.Changes.LogOutEverywhereOnDisable

      # A super-admin change reloads the user's open pages; the admin pages
      # checked the flag when they mounted.
      change {Alternera.Accounts.Changes.BroadcastAccessChanged, subject: :user}
      change {Alternera.Accounts.Changes.EndGuestPassword, on: :super_admin}
      require_atomic? false
    end

    update :record_sign_in do
      description "Record the timestamp of a successful sign-in"
      accept []
      require_atomic? false

      change fn changeset, _context ->
        Ash.Changeset.change_attribute(changeset, :last_signed_in_at, DateTime.utc_now())
      end
    end

    update :set_current_tenant do
      accept [:current_tenant_id]
      require_atomic? false

      validate fn changeset, _context ->
        tenant_id = Ash.Changeset.get_attribute(changeset, :current_tenant_id)
        user_id = changeset.data.id

        # Check if user has membership in this tenant
        case UserTenantMembership.by_user_and_tenant(user_id, tenant_id,
               actor: Alternera.SystemActor.new()
             ) do
          {:ok, [_membership | _]} ->
            :ok

          _ ->
            {:error, field: :current_tenant_id, message: "You don't have access to this tenant"}
        end
      end
    end

    # A guest's choice between the tenants they are a guest in (plan 072
    # phase 9): `AlterneraWeb.GuestAuth` checks the guest membership first.
    # The system actor only; `set_current_tenant` stays for members.
    update :set_guest_tenant do
      accept [:guest_tenant_id]
    end

    # Taking a guest login away turns off a user made for it
    # (`Accounts.GuestLogins.take_away/2`); only such a user is turned on
    # again by a new invitation. One the installation turned off
    # (`:update_admin_status`) stays off.
    update :disable_guest do
      accept []
      change set_attribute(:disabled, true)
      change set_attribute(:guest_disabled, true)
      change {Alternera.Accounts.Changes.InvalidateApiKeyCache, field: :id}
      change Alternera.Accounts.Changes.LogOutEverywhereOnDisable
      require_atomic? false
    end

    update :enable_guest do
      accept []
      validate attribute_equals(:guest_disabled, true)
      change set_attribute(:disabled, false)
      change set_attribute(:guest_disabled, false)
      change {Alternera.Accounts.Changes.InvalidateApiKeyCache, field: :id}
      require_atomic? false
    end

    read :sign_in_with_password do
      description "Attempt to sign in using a email and password."
      get? true

      argument :email, :ci_string do
        description "The email to use for retrieving the user."
        allow_nil? false
      end

      argument :password, :string do
        description "The password to check for the matching user."
        allow_nil? false
        sensitive? true
      end

      # Disabled users cannot sign in; the empty lookup keeps timing/error
      # parity with a wrong email (SignInPreparation's dummy hash).
      prepare Alternera.Accounts.Preparations.RejectDisabledUsers

      # Free-mode installations sign in with the literal username "admin";
      # this maps it to the super admin (and rejects everything else) before
      # the stock preparation runs. PRO installations are untouched.
      prepare Alternera.Accounts.Preparations.FreeModeAdminSignIn

      # Per-address and per-account limits on failed attempts. After the
      # "admin" mapping above (it counts the account actually looked up),
      # before the password check below (a throttled attempt never reaches it).
      prepare Alternera.Accounts.Preparations.ThrottleSignIn

      # validates the provided email and password and generates a token
      prepare AshAuthentication.Strategy.Password.SignInPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    # The guest strategies' actions (plan 072 phase 9), written out rather
    # than left to AshAuthentication so that they carry our checks. A link
    # is asked for only from the sign-in page (`AlterneraWeb.SignInLive`,
    # which limits how often), and only a user made for a guest login is
    # found: `/auth/user/magic_link/request` finds nobody, and nobody else
    # gets a token row. There is nothing to ask for through the invitation
    # strategy.
    read :request_magic_link do
      argument :email, :ci_string, allow_nil?: false
      prepare Alternera.Accounts.Preparations.OnlyLinkGuests
      prepare AshAuthentication.Strategy.MagicLink.RequestPreparation
    end

    # Nobody is found, so nothing is made or sent: only GuestLogins makes
    # an invitation. The preparation is there because the strategy wants it.
    read :request_invitation do
      argument :email, :ci_string, allow_nil?: false
      filter expr(false)
      prepare AshAuthentication.Strategy.MagicLink.RequestPreparation
    end

    read :sign_in_with_magic_link do
      get? true
      argument :token, :string, allow_nil?: false, sensitive?: true
      prepare Alternera.Accounts.Preparations.RejectDisabledUsers
      prepare build(filter: [made_for_guest: true])
      prepare AshAuthentication.Strategy.MagicLink.SignInPreparation
      metadata :token, :string, allow_nil?: false
    end

    # An invitation signs in only once it was accepted on the welcome page,
    # and only the user it was made for (`Preparations.AcceptedInvitation`).
    read :sign_in_with_invitation do
      get? true
      argument :token, :string, allow_nil?: false, sensitive?: true
      prepare Alternera.Accounts.Preparations.RejectDisabledUsers
      prepare Alternera.Accounts.Preparations.AcceptedInvitation
      prepare AshAuthentication.Strategy.MagicLink.SignInPreparation
      metadata :token, :string, allow_nil?: false
    end

    read :sign_in_with_token do
      # In the generated sign in components, we validate the
      # email and password directly in the LiveView
      # and generate a short-lived token that can be used to sign in over
      # a standard controller action, exchanging it for a standard token.
      # This action performs that exchange. If you do not use the generated
      # liveviews, you may remove this action, and set
      # `sign_in_tokens_enabled? false` in the password strategy.

      description "Attempt to sign in using a short-lived sign in token."
      get? true

      argument :token, :string do
        description "The short-lived sign in token."
        allow_nil? false
        sensitive? true
      end

      # A sign-in token minted just before the account was disabled must not
      # be exchangeable for a session.
      prepare Alternera.Accounts.Preparations.RejectDisabledUsers

      # validates the provided sign in token and generates a token
      prepare AshAuthentication.Strategy.Password.SignInWithTokenPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    create :register_with_password do
      description "Register a new user with a email and password."

      argument :email, :ci_string do
        allow_nil? false
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      # Sets the email from the argument
      change set_attribute(:email, arg(:email))

      # Hashes the provided password
      change AshAuthentication.Strategy.Password.HashPasswordChange

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange

      # validates that the password matches the confirmation
      validate AshAuthentication.Strategy.Password.PasswordConfirmationValidation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    create :create_guest do
      description """
      Make the login of a guest an admin invites (plan 072 phase 9), with
      no password: the guest signs in with a link by mail, or sets a
      password when they open the invitation (`:set_guest_password`). Run
      by `Accounts.GuestLogins` as the system.
      """

      accept [:email, :name]
      change set_attribute(:made_for_guest, true)
    end

    update :set_guest_password do
      description """
      The password a guest chooses when they open the invitation, or later
      on their own page (`GuestLogins.use_password/2`).
      """

      require_atomic? false
      accept []

      argument :password, :string do
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        allow_nil? false
        sensitive? true
      end

      validate confirm(:password, :password_confirmation)
      validate attribute_does_not_equal(:disabled, true), message: "this account is disabled"
      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}
    end

    # A guest who goes from a password to a link by mail
    # (`GuestLogins.use_link/1`): the password stops working at once.
    # Changing `hashed_password` ends every session of the user
    # (`Changes.RevokeTokensOnPasswordChange`). So does a guest who becomes a
    # member or a super admin (`Changes.EndGuestPassword`). The system actor
    # only.
    update :clear_guest_password do
      require_atomic? false
      accept []
      validate attribute_equals(:made_for_guest, true)
      change set_attribute(:hashed_password, nil)
      change Alternera.Accounts.Changes.BroadcastSessionsRevoked
    end

    action :request_password_reset_token do
      description "Send password reset instructions to a user if they exist."

      argument :email, :ci_string do
        allow_nil? false
      end

      # creates a reset token and invokes the relevant senders; Free-mode
      # installations silently ignore the request (console reset only)
      run {Alternera.Accounts.Actions.GatedRequestPasswordReset, action: :get_by_email}
    end

    read :get_by_email do
      description "Looks up a user by their email"
      get? true

      argument :email, :ci_string do
        allow_nil? false
      end

      # Only used by the password-reset request flow — a disabled user must
      # not be sent reset tokens. Bear this filter in mind before reusing the
      # action for anything else.
      prepare Alternera.Accounts.Preparations.RejectDisabledUsers

      filter expr(email == ^arg(:email))
    end

    update :reset_password_with_token do
      # The function-based validations below (disabled check, free-mode gate)
      # cannot run atomically.
      require_atomic? false

      argument :reset_token, :string do
        allow_nil? false
        sensitive? true
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      # A disabled user must not reset their password: completing a reset
      # signs the user in (AuthController stores the session on success).
      # The lookup paths are filtered too, but this action operates on an
      # already-loaded record, so it needs its own check.
      validate fn changeset, _context ->
        if changeset.data.disabled == true do
          Logger.warning("Refused password reset for disabled user #{changeset.data.id}")

          {:error,
           field: :reset_token, message: "password reset is not available for this account"}
        else
          :ok
        end
      end

      # Free mode has no email-based reset; refuse even a valid token (one
      # could have been minted before a PRO installation was downgraded).
      validate fn changeset, _context ->
        if Alternera.Licensing.feature_enabled?(:multi_user) do
          :ok
        else
          Logger.warning(
            "Free-mode: refused password reset with token (email-based reset is disabled)"
          )

          {:error,
           field: :reset_token, message: "password reset is not available on this installation"}
        end
      end

      # validates the provided reset token
      validate AshAuthentication.Strategy.Password.ResetTokenValidation

      # validates that the password matches the confirmation
      validate AshAuthentication.Strategy.Password.PasswordConfirmationValidation

      # Hashes the provided password
      change AshAuthentication.Strategy.Password.HashPasswordChange

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange

      # The user picked this password themselves.
      change set_attribute(:must_change_password, false)
      change Alternera.Accounts.Changes.BroadcastSessionsRevoked
    end

    read :sign_in_with_api_key do
      argument :api_key, :string, allow_nil?: false, sensitive?: true

      # The key's own disabled/expiry are checked via valid_api_keys; this
      # rejects keys whose OWNER is disabled.
      prepare Alternera.Accounts.Preparations.RejectDisabledUsers
      prepare Alternera.Accounts.Preparations.RejectGuestOnlyUsers
      prepare AshAuthentication.Strategy.ApiKey.SignInPreparation
    end

    read :api_read do
      description "Paginated API read for users with search filtering"

      argument :email, :string do
        description "Filter by email (partial match, case-insensitive)"
      end

      argument :name, :string do
        description "Filter by name (partial match, case-insensitive)"
      end

      pagination offset?: true, default_limit: 100, max_page_size: 1000

      prepare {Alternera.Accounts.Preparations.ScopeToPinnedKeyTenant, scope: :member}

      prepare fn query, _context ->
        require Ash.Query

        query = Ash.Query.sort(query, email: :asc)

        query =
          case Ash.Query.get_argument(query, :email) do
            nil -> query
            email -> Ash.Query.filter(query, contains(email, ^email))
          end

        case Ash.Query.get_argument(query, :name) do
          nil -> query
          name -> Ash.Query.filter(query, contains(name, ^name))
        end
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can do anything with users
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Allow users to read themselves or users who share a tenant with them
    policy action_type(:read) do
      authorize_if expr(id == ^actor(:id))
      authorize_if Alternera.Policies.SharesTenantWithActor
    end

    # Allow users to update their own preferences (actor must be the same user)
    bypass action(:update_preferences) do
      authorize_if expr(id == ^actor(:id))
    end

    bypass action(:update_assistant_preferences) do
      authorize_if expr(id == ^actor(:id))
    end

    # Allow users to set their current tenant
    bypass action(:set_current_tenant) do
      authorize_if expr(id == ^actor(:id))
    end

    # Allow users to change their own password
    bypass action(:change_password) do
      authorize_if expr(id == ^actor(:id))
    end

    # Allow users to change their own email (current-password gated, and
    # held unapplied until confirmed — see :change_email and the
    # confirm_change add-on). Gated on :multi_user: the Free tier signs its
    # single admin in by username, and the address is only a login once
    # several users sign in by email. A bypass that does not authorize falls
    # through, and no policy below matches, so unlicensed is forbidden.
    bypass action(:change_email) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :multi_user}
      authorize_if expr(id == ^actor(:id))
    end

    # Allow recording sign-in for the user themselves (called during auth flow)
    bypass action(:record_sign_in) do
      authorize_if expr(id == ^actor(:id))
    end

    # Free tier is a single-user installation: the seeded default admin, which
    # can still be updated (see the self-service bypasses above). Creation is
    # already impossible there without this policy — the super-admin bypass is
    # PRO-gated and nothing else authorizes creates, so Ash's default deny
    # applies — but that is emergent, not stated. Spelling it out means adding
    # a create policy later (say, for tenant admins) cannot silently hand user
    # creation to Free-tier installations.
    policy action_type(:create) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :multi_user}
      authorize_if {Alternera.Policies.SuperAdminCheck, []}
    end

    # :admin_set_password (`require_atomic? false`) needs its OWN policy,
    # unlike most other uncovered update actions — see the NOTE below for why
    # the "no policy condition matches ⇒ denied" default that protects THOSE
    # turned out NOT to protect a non-atomic action the same way (verified
    # empirically: without this policy, a non-super-admin actor reached the
    # in-action validation — an Ash.Error.Invalid — instead of being denied
    # at the policy layer with Ash.Error.Forbidden). The in-action validation
    # stays regardless: it is what stops the `SystemActor` and
    # `AshAuthenticationInteraction` bypasses below, which this policy
    # cannot reach (a matching bypass short-circuits every other policy,
    # this one included) and which also checks `:multi_user`, deliberately
    # a different gate than `SuperAdminCheck`'s own `:super_admin_bypass`.
    policy action(:admin_set_password) do
      authorize_if {Alternera.Policies.SuperAdminCheck, []}
    end

    # NOTE: no blanket default-deny policy here on purpose for the REST of
    # this resource's actions. Ash denies when no policy condition matches
    # for an ATOMIC-eligible action (the authorization expression is "at
    # least one non-bypass condition matched AND all matching policies
    # authorized", seeded false) — confirmed empirically for the primary
    # :update action — so anything atomic-eligible and not covered above is
    # still forbidden. A `require_atomic? false` action is the exception:
    # give it an explicit policy, as above, rather than relying on this.
    #
    # A `policy always() do forbid_if always() end` block looks like belt-and-
    # braces but is actively harmful: its condition matches every request while
    # it can never authorize, so it ANDs away the action_type(:read) policy
    # above and denies self-reads too. That broke the profile/security tab
    # ("Failed to load user data") and therefore password changes for every
    # non-super-admin — which on a Free-tier installation is every user, since
    # the super-admin bypass is PRO-gated.
  end

  changes do
    # Deleting a user must revoke their cached API key authentications too.
    # Scoped to :destroy here; the disable path is on :update_admin_status
    # below, deliberately not on every update — record_sign_in and preference
    # writes fire during ordinary UI use and would flush the cache needlessly.
    change {Alternera.Accounts.Changes.InvalidateApiKeyCache, field: :id},
      on: [:destroy]

    # And their sessions: stored tokens revoked, connected LiveViews sent to
    # the sign-in page, as on disable (see the change's moduledoc).
    change Alternera.Accounts.Changes.LogOutEverywhereOnDestroy, on: [:destroy]
    change Alternera.Assistant.Changes.ForgetConversationsOnUserDestroy, on: [:destroy]

    # Revokes stored tokens whenever `hashed_password` changes, on EVERY
    # :update action — replaces the (inert, see the `log_out_everywhere`
    # add-on's `apply_on_password_change?` comment above) library mechanism.
    # See the change module's moduledoc for why this must be a global,
    # before_action-based change rather than an action-scoped after_action
    # one. A cheap in-memory check (`changing_attribute?/2`, no DB call) on
    # every :update, including hot paths like :record_sign_in — negligible.
    change Alternera.Accounts.Changes.RevokeTokensOnPasswordChange, on: [:update]

    # And the links mailed to an address whenever the address changes.
    change Alternera.Accounts.Changes.RevokeLinksOnEmailChange, on: [:update]

    # And what signs users in while the database is away.
    change Alternera.Accounts.Changes.TellOfUser, on: [:create, :update, :destroy]
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? true
      public? true
      description "User's display name"
    end

    attribute :email, :ci_string do
      allow_nil? false
      public? true
    end

    # Nil for a guest who signs in with a link only: the password strategy
    # leaves out a user with no hash, so nobody signs in with a password.
    attribute :hashed_password, :string do
      allow_nil? true
      sensitive? true
    end

    attribute :confirmed_at, :utc_datetime_usec

    attribute :email_change_confirmed_at, :utc_datetime_usec do
      description """
      confirmed_at_field for the confirm_change add-on (self-service
      :change_email) — deliberately separate from :confirmed_at so that
      auto_confirm_actions on :claim_initial_setup/:update (which stamp
      unconditionally, even for an update that never touches :email) cannot
      flip a user's account-confirmed status. Nothing renders this field;
      it exists only so confirm_change has somewhere to stamp.
      """
    end

    attribute :email_change_requested_at, :utc_datetime_usec do
      description """
      Stamped by :change_email on every accepted request (not just
      confirmed ones) and checked by that action's cooldown validation —
      a second request within #{@email_change_cooldown_seconds} seconds of
      the last one is refused. Deliberately not one of the confirm_change
      add-on's monitor_fields: inhibit_updates? only clears monitor_fields
      (`:email`) from the changeset, so this attribute is still written
      even though `:email` itself is held back for confirmation. Nothing
      renders this field either; it exists only for the throttle.
      """
    end

    attribute :is_super_admin, :boolean do
      description "System-wide administrator with access to all tenants"
      default false
      public? true
    end

    attribute :disabled, :boolean do
      description "Whether this user account is disabled"
      default false
      public? true
    end

    attribute :made_for_guest, :boolean do
      description """
      Made by a guest invitation (`:create_guest`), not an account of its
      own: only such a user is turned off when its last login is taken
      away, signs in with an invitation, or is sent links by mail.
      """

      default false
      allow_nil? false
    end

    attribute :guest_disabled, :boolean do
      description "Turned off because its guest login was taken away, not by the installation."
      default false
      allow_nil? false
    end

    attribute :guest_tenant_id, :uuid do
      description "The tenant a guest of several is in on the guest pages; members keep current_tenant_id."
      allow_nil? true
    end

    attribute :must_change_password, :boolean do
      description """
      Forces a password change on the next web sign-in. Set for passwords
      that were printed in the open (console reset); cleared when the user
      sets a password themselves.
      """

      default false
      allow_nil? false
    end

    attribute :setup_pending, :boolean do
      description """
      First-run setup: the seeds create the bootstrap admin with an unusable
      random password and this flag set; the first visit to the web UI claims
      the installation by setting a real password (claim_initial_setup),
      which clears it. Never true again afterwards.
      """

      default false
      allow_nil? false
    end

    attribute :timezone, :string do
      description "User's preferred timezone for displaying dates/times"
      default "UTC"
      public? true
      constraints max_length: 100
    end

    attribute :auto_pause_on_expand, :boolean do
      description "Automatically pause updates when rows are expanded in the monitor"
      default false
      public? true
    end

    attribute :pause_on_focus_lost, :boolean do
      description "Pause live updates when browser window loses focus (may not work reliably on multi-monitor setups)"
      default true
      public? true
    end

    attribute :default_editor_layout, :string do
      description "The layout a pipeline or a test opens in when the address names none: horizontal, vertical, parallel or text; empty means each one's own default."
      allow_nil? true
      public? true
    end

    attribute :assistant_backend, :string do
      description "The assistant backend this user's new conversations use; empty means the installation's default."
      allow_nil? true
      public? true
    end

    attribute :pipeline_suggestions, :boolean do
      description "Whether the Text layouts (a pipeline's, a test's) offer this user Suggest, where the tenant allows it (`Assistant.Completion`)."
      default true
      allow_nil? false
      public? true
    end

    attribute :assistant_auto_approve, {:array, :atom} do
      description "The groups of the assistant's card tools this user lets run without a permission card, where the tenant allows them (`Assistant.AutoApprove`): writes, deletes, settings, trust, outbound."
      default []
      allow_nil? false
      public? true
      constraints items: [one_of: [:writes, :deletes, :settings, :trust, :outbound]]
    end

    attribute :assistant_sidebar_open, :boolean do
      description "Whether the assistant sidebar is open when you load a page."
      default false
      allow_nil? false
      public? true
    end

    attribute :assistant_new_conversation_at, :utc_datetime_usec do
      description "When you last pressed New conversation in the assistant sidebar. Until a conversation is used after it, a page opens the sidebar on a new conversation rather than the latest one."
      allow_nil? true
      public? true
    end

    attribute :assistant_show_tools, :boolean do
      description "Whether the assistant sidebar shows the agent's tool calls; permission cards always show."
      default true
      allow_nil? false
      public? true
    end

    attribute :current_tenant_id, :uuid do
      description "The currently active tenant for this user's session"
      public? true
    end

    attribute :last_signed_in_at, :utc_datetime_usec do
      description "Timestamp of the user's last successful sign-in"
      allow_nil? true
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    has_many :valid_api_keys, Alternera.Accounts.ApiKey do
      filter expr(valid)
    end

    # Members only: a guest's membership (role `:guest`) is left out, so
    # every policy that asks `exists(tenant_memberships, ...)` refuses a guest
    # (`Preparations.LeaveOutGuests`).
    has_many :tenant_memberships, Alternera.Accounts.UserTenantMembership do
      filter expr(role != :guest)
    end

    # A guest's memberships (plan 072 phase 9), read through `:with_guests`,
    # which the membership read's guest filter lets through.
    has_many :guest_memberships, Alternera.Accounts.UserTenantMembership do
      read_action :with_guests
      filter expr(role == :guest)
    end

    belongs_to :current_tenant, Alternera.Accounts.Tenant do
      define_attribute? false
      source_attribute :current_tenant_id
    end
  end

  identities do
    identity :unique_email, [:email]
  end
end
