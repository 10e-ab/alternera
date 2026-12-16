defmodule Alternera.Accounts.Changes.RevokeTokensOnPasswordChange do
  @moduledoc """
  Resource-level GLOBAL change (`changes do change ..., on: [:update] end` on
  `Alternera.Accounts.User`) that revokes the record's stored tokens
  whenever `hashed_password` is changing — replacing the `log_out_everywhere`
  add-on's own `apply_on_password_change?` DSL option, which is declared
  `false` on this resource because it can never actually fire here (see
  "Why not `apply_on_password_change?`" below). Protects every CURRENT
  password-changing action (`:change_password`, `:console_reset_password`,
  `:reset_password_with_token`, `:admin_set_password`) and any FUTURE one
  automatically — nothing needs to be added to a new action's own `changes`
  list.

  ## API keys too

  The same step disables the user's own API keys (every key without a
  `conversation_id`). A key is not a token, and `POST /api/auth/api-keys`
  trades an email and password for one valid up to 365 days with the user's
  role, so a password learned once became a credential that every recovery
  step (a password change, a reset by mail, an administrator's or the
  console's reset) left working. Disabled rather than deleted, so the user
  sees on the API keys page what was cut off and a CLI signs in again. The
  assistant's conversation keys are left alone: they are minted for one
  conversation's subprocess, live 24 hours and are never handed to a
  person. The key cache is emptied for the user once the change commits.

  ## Why not `apply_on_password_change?`

  That option installs a change guarded by `where: [{Changing,
  field: :hashed_password, touching?: true}]`. `Changing/touching?: true`
  reads `changeset.attributes`/`changeset.casted_attributes` SYNCHRONOUSLY,
  at the point Ash is walking the resource's `changes` list while building
  the changeset (`deps/ash/lib/ash/changeset/changeset.ex`, the
  `{%{change: {module, opts}, where: where}, changeset}` clause). But
  `AshAuthentication.Strategy.Password.HashPasswordChange`'s non-atomic
  `change/3` does not touch the changeset synchronously at all — it just
  calls `Changeset.before_action(changeset, fn changeset -> ... end)`, and
  the actual `force_change_attribute(:hashed_password, hash)` only happens
  when THAT hook runs, at commit time, strictly after every `where:`-guarded
  change has already been decided. So the `where:` clause always sees
  `hashed_password` as NOT changing, and the add-on's change is skipped —
  confirmed directly (not assumed): a token minted before a real
  `:change_password` call still verified successfully with
  `AshAuthentication.Jwt.verify/2` afterward, while calling
  `log_out_everywhere`'s action directly on the same user correctly made
  that verification fail.

  ## Why `before_action`, not `after_action`

  A GLOBAL (resource-level) change's hooks fire AFTER the action's own
  DECLARED changes' hooks of the same kind — confirmed with a throwaway
  in-memory Ash resource: an action-level `after_action` hook always ran
  before a resource-level one, and a resource-level `before_action` hook
  correctly saw an attribute an action-level `before_action` hook (mimicking
  `HashPasswordChange`) had staged moments earlier. Put together:

    * A `before_action` hook here runs AFTER `HashPasswordChange`'s own
      `before_action` (also action-level) — so `changing_attribute?/2`
      correctly sees the staged password hash.
    * Ash runs every `before_action` hook, for every change, before ANY
      `after_action` hook runs. `:reset_password_with_token` mints and
      STORES the user's fresh sign-in token from
      `AshAuthentication.GenerateTokenChange`'s `after_action` hook — an
      `after_action`-based revocation here would run AFTER that token was
      stored and immediately kill the very session the reset is supposed to
      grant. A `before_action` hook is guaranteed to run first, so the fresh
      token is minted (and stored) only after this has already revoked
      whatever came before it.

  Revocation therefore happens inside the SAME transaction as the rest of
  the update, using `changeset.data` (the pre-image, loaded before this
  update began) rather than waiting for the post-commit record — revocation
  is keyed by subject/user id, which does not change.

  ## Fail closed, except `:console_reset_password`

  A revocation failure adds an error to the changeset, which rolls the
  WHOLE password change back (`Ash.Error.Forbidden`/`Invalid` reaches the
  caller, `Logger.error` either way) — "the password changed but the old
  session is still valid" is exactly the hole this module exists to close,
  so leaving it open on a revocation error would silently reintroduce it.

  The one exception is `:console_reset_password`
  (`Alternera.Admin.reset_admin_password/0`), which fails OPEN (logs at
  `:error`, but lets the password reset itself commit): it is the
  last-resort recovery path for a locked-out installation, its own
  moduledoc already documents it as such, and a narrow fault in the
  revocation subsystem must never be able to brick the one escape hatch
  shell access is supposed to guarantee. This is a real gap ONLY on that one
  path, ONLY when revocation genuinely fails, and console access already
  presupposes the operator owns the box outright; the reset already forces
  `must_change_password`, so the exposure is bounded and printed-once. A
  general DB outage would have failed the reset write itself the same way
  (same Repo, same transaction), so this exception is not a broader
  fail-open than the reset already had.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.{ApiKey, ApiKeyCache}

  @doc false
  def actions_that_fail_open, do: [:console_reset_password]

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      if Ash.Changeset.changing_attribute?(changeset, :hashed_password) do
        revoke_and_handle(changeset, context)
      else
        changeset
      end
    end)
    |> Ash.Changeset.after_transaction(fn
      changeset, {:ok, _user} = result ->
        # The keys disabled above may sit in the authentication cache.
        # Unconditional: the hook cannot see whether the password changed,
        # and an emptied cache costs one database read per key.
        if password_action?(changeset), do: ApiKeyCache.invalidate_user(changeset.data.id)
        result

      _changeset, result ->
        result
    end)
  end

  # Only the actions that can change the password empty the cache; the
  # ordinary updates this change also rides on (`record_sign_in`, preference
  # writes) must not flush it.
  defp password_action?(changeset),
    do: Enum.any?(changeset.action.arguments, &(&1.name in [:password, :password_confirmation]))

  @impl true
  def atomic(changeset, _opts, _context) do
    # Every password-changing action on this resource sets
    # `require_atomic? false` today, so this branch is not reachable yet —
    # it exists so a FUTURE atomic-eligible action that starts changing
    # `hashed_password` fails loudly (forced non-atomic) instead of silently
    # skipping revocation the same way `apply_on_password_change?` did.
    # Every other current `:update` action never touches `hashed_password`
    # at all, so this is a cheap, correct no-op for them, and an
    # atomic-eligible action added later keeps running atomically.
    if Ash.Changeset.changing_attribute?(changeset, :hashed_password) do
      {:not_atomic,
       "revoking tokens on a password change must inspect the staged attribute inside a " <>
         "before_action hook, after HashPasswordChange (non-atomic-only on this resource's " <>
         "password actions) has run"}
    else
      {:ok, changeset}
    end
  end

  defp revoke_and_handle(changeset, context) do
    strategy = AshAuthentication.Info.strategy!(changeset.resource, :log_out_everywhere)
    opts = Ash.Context.to_opts(context)

    strategy
    |> AshAuthentication.Strategy.action(:log_out_everywhere, %{user: changeset.data}, opts)
    |> then(fn
      :ok -> disable_api_keys(changeset.data.id)
      error -> error
    end)
    |> handle_revocation_result(changeset)
  end

  defp disable_api_keys(user_id) do
    result =
      ApiKey
      |> Ash.Query.filter(user_id == ^user_id and is_nil(conversation_id) and disabled == false)
      |> Ash.bulk_update(:update, %{disabled: true},
        authorize?: false,
        strategy: [:stream],
        return_errors?: true,
        stop_on_error?: true
      )

    case result do
      %Ash.BulkResult{status: :success} ->
        :ok

      %Ash.BulkResult{errors: errors} ->
        {:error, Ash.Error.to_error_class(errors || "disabling API keys failed")}
    end
  end

  @doc false
  def handle_revocation_result(:ok, changeset), do: changeset

  def handle_revocation_result({:error, error}, changeset) do
    Logger.error(
      "[RevokeTokensOnPasswordChange] failed to revoke tokens for user " <>
        "#{changeset.data.id} during #{inspect(changeset.action.name)}: #{inspect(error)}"
    )

    if changeset.action.name in actions_that_fail_open() do
      Logger.error(
        "[RevokeTokensOnPasswordChange] #{inspect(changeset.action.name)} is the last-resort " <>
          "recovery path and fails OPEN on a revocation error — the password change proceeds " <>
          "with the target's old tokens NOT revoked. Investigate the revocation failure above."
      )

      changeset
    else
      Ash.Changeset.add_error(changeset, error)
    end
  end
end
