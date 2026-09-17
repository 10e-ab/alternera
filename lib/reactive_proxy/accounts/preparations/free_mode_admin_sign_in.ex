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
    # Email sign-in comes with the multi_user feature, whether from a full
    # licence or a subset key that grants it; only then can the accounts the
    # Users tab creates sign in at all.
    if ReactiveProxy.Licensing.feature_enabled?(:multi_user) do
      query
    else
      handle_free_mode(query)
    end
  end

  defp handle_free_mode(query) do
    # Preparations run before argument casting is settled, so the raw value
    # can be anything a client managed to submit (e.g. a map from a
    # hand-crafted `user[email][x]=1` payload) — never assume a string.
    input =
      case Ash.Query.get_argument(query, :email) do
        %Ash.CiString{} = value -> value |> to_string() |> String.trim() |> String.downcase()
        value when is_binary(value) -> value |> String.trim() |> String.downcase()
        _other -> nil
      end

    case input do
      "admin" ->
        case ReactiveProxy.Admin.super_admin() do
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
end
