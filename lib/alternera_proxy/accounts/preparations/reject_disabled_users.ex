defmodule AlterneraProxy.Accounts.Preparations.RejectDisabledUsers do
  @moduledoc """
  Filters disabled users out of authentication lookups.

  Attached to every read action that authenticates or re-authenticates a user:

    * `:sign_in_with_password` — a disabled user cannot start a new session.
      The filter makes the lookup come back empty, so `SignInPreparation`
      runs its dummy-hash timing simulation and returns the same generic
      authentication error as a wrong email/password — no account-state
      enumeration.
    * `:sign_in_with_token` — a short-lived sign-in token minted just before
      the account was disabled cannot be exchanged for a session.
    * `:sign_in_with_api_key` — a valid API key stops authenticating the
      moment its owner is disabled (the key's own `disabled`/expiry are
      separate, key-level checks).
    * `:get_by_subject` — the per-request session/bearer lookup, so disabling
      a user ends their existing sessions on their next request.
    * `:get_by_email` — only used by the password-reset request flow; a
      disabled user is not sent reset tokens.

  `reset_password_with_token` carries its own validation instead (it operates
  on an already-loaded record, not a lookup).
  """
  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(query, _opts, _context) do
    Ash.Query.filter(query, disabled != true)
  end
end
