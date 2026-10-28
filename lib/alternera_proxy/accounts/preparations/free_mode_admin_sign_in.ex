defmodule AlterneraProxy.Accounts.Preparations.FreeModeAdminSignIn do
  @moduledoc """
  Handles the literal username `admin` on the `:sign_in_with_password` action.
  Runs before `AshAuthentication.Strategy.Password.SignInPreparation`.

  Three cases, keyed on whether the `multi_user` feature is enabled (a full
  PRO licence or a subset key that grants it) and, when it is, on whether the
  super admin's stored email is still the address `priv/repo/seeds.exs` seeds
  it with (`AlterneraProxy.Admin.seeded_email/0`):

    * `multi_user` OFF (Free mode) — single-user installation. Identity
      `admin` (case-insensitive, trimmed) is rewritten to the super admin's
      stored email so the normal sign-in machinery (password check, token
      generation) applies unchanged. ANY other identity is forced to match no
      user — entering the underlying email directly is deliberately not
      accepted; `admin` is the only login.

    * `multi_user` ON, super admin's email still the seeded placeholder —
      Free-mode first-run setup never asked the operator to change the
      seeded address, and there is no other way to learn it once `admin`
      stops resolving, so `admin` keeps working as an alias for the super
      admin. Every other identity passes through UNTOUCHED so normal email
      sign-in keeps working for every other account — this must NOT deny
      like the Free-mode branch above.

    * `multi_user` ON, super admin's email changed — full no-op. `admin` is
      just an ordinary (non-matching) email at that point; whoever changed
      the address has a real one to sign in with.
  """
  use Ash.Resource.Preparation

  require Ash.Query
  require Logger

  @impl true
  def prepare(query, _opts, _context) do
    if AlterneraProxy.Licensing.feature_enabled?(:multi_user) do
      handle_licensed(query)
    else
      handle_free_mode(query)
    end
  end

  # Free mode: `admin` is the only login, whatever the stored address is —
  # everything else is denied outright.
  defp handle_free_mode(query) do
    case normalized_identity(query) do
      "admin" ->
        case AlterneraProxy.Admin.super_admin() do
          {:ok, admin} ->
            Ash.Query.set_argument(query, :email, to_string(admin.email))

          {:error, reason} ->
            Logger.error(
              "Free-mode sign-in: could not resolve the super-admin user for the \"admin\" login: #{inspect(reason)}"
            )

            # Fail closed: never fall through to a literal email match on
            # "admin" — deny explicitly, same as the non-admin branch.
            Ash.Query.filter(query, false)
        end

      _other ->
        # Never log the rejected input — a typo could put a password in it.
        Logger.warning("Free-mode sign-in: rejected non-\"admin\" login identity")
        Ash.Query.filter(query, false)
    end
  end

  # multi_user is enabled (a full licence or a subset key that grants only
  # multi_user): email sign-in is the normal path for every account, so any
  # identity other than the literal "admin" must pass through UNTOUCHED —
  # denying it here (like the Free-mode branch does) would lock out every
  # other user. `admin` itself stays a working alias for the super admin
  # ONLY while nobody has changed that account's address away from the
  # seeded placeholder — the address Free-mode first-run setup never asked
  # the operator to replace, and which the operator therefore has no other
  # way to learn once it stops working as a login.
  defp handle_licensed(query) do
    case normalized_identity(query) do
      "admin" ->
        case AlterneraProxy.Admin.super_admin() do
          {:ok, %{email: email} = admin} ->
            if seeded_email?(email) do
              Ash.Query.set_argument(query, :email, to_string(admin.email))
            else
              # Address already changed: "admin" is no longer special —
              # leave the query untouched, same as any other identity.
              query
            end

          {:error, reason} ->
            Logger.error(
              "Sign-in: could not resolve the super-admin user while checking the \"admin\" alias: #{inspect(reason)}"
            )

            # Fail closed: we cannot tell whether the seeded address is
            # still active, so never fall through to a literal email match
            # on "admin" — deny explicitly.
            Ash.Query.filter(query, false)
        end

      _other ->
        query
    end
  end

  defp seeded_email?(email) do
    String.downcase(to_string(email)) == String.downcase(AlterneraProxy.Admin.seeded_email())
  end

  defp normalized_identity(query) do
    # Preparations run before argument casting is settled, so the raw value
    # can be anything a client managed to submit (e.g. a map from a
    # hand-crafted `user[email][x]=1` payload) — never assume a string.
    case Ash.Query.get_argument(query, :email) do
      %Ash.CiString{} = value -> value |> to_string() |> String.trim() |> String.downcase()
      value when is_binary(value) -> value |> String.trim() |> String.downcase()
      _other -> nil
    end
  end
end
