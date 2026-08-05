defmodule ReactiveProxy.Accounts.Preparations.FreeModeAdminSignIn do
  @moduledoc """
  Free-mode (non-PRO) installations are single-user: the only login is the
  super-admin account, entered as the literal username `admin` — never an
  email address.

  Runs before `AshAuthentication.Strategy.Password.SignInPreparation` on the
  `:sign_in_with_password` action:

    * PRO installations: no-op, email sign-in unchanged.
    * Free mode, identity `admin` (case-insensitive, trimmed): rewrites the
      `:email` argument to the super admin's stored email so the normal
      sign-in machinery (password check, token generation) applies unchanged.
    * Free mode, anything else: forces the lookup to match no user, so the
      attempt fails with the same generic authentication error as a wrong
      password. Entering the underlying email directly is deliberately not
      accepted — `admin` is the only login.
  """
  use Ash.Resource.Preparation

  require Ash.Query
  require Logger

  @impl true
  def prepare(query, _opts, _context) do
    if ReactiveProxy.Licensing.pro?() do
      query
    else
      handle_free_mode(query)
    end
  end

  defp handle_free_mode(query) do
    input =
      query
      |> Ash.Query.get_argument(:email)
      |> to_string()
      |> String.trim()
      |> String.downcase()

    case input do
      "admin" ->
        case ReactiveProxy.Admin.super_admin() do
          {:ok, admin} ->
            Ash.Query.set_argument(query, :email, to_string(admin.email))

          {:error, reason} ->
            Logger.error(
              "Free-mode sign-in: could not resolve the super-admin user for the \"admin\" login: #{inspect(reason)}"
            )

            # Leave the query untouched: the identity "admin" matches no
            # user's email, so the attempt fails with the generic
            # authentication error.
            query
        end

      _other ->
        # Never log the rejected input — a typo could put a password in it.
        Logger.warning("Free-mode sign-in: rejected non-\"admin\" login identity")
        Ash.Query.filter(query, false)
    end
  end
end
