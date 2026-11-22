defmodule AlterneraProxy.Admin do
  @moduledoc """
  Operator/console administration helpers.

  Password recovery (generates a new password and prints it to stdout):

      # Dev / source checkout (server may be running or stopped):
      mix alternera_proxy.reset_admin_password

      # Compiled release, server running:
      bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password()"

      # Compiled release, server stopped:
      bin/alternera_proxy eval "AlterneraProxy.Release.reset_admin_password()"

  Each form takes an optional account email. It is required once an
  installation has more than one super admin, where picking for the operator
  means a coin flip between accounts:

      mix alternera_proxy.reset_admin_password admin@example.com
      bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password(\\"admin@example.com\\")"

  Anyone with shell access to the server already owns the installation, so
  this adds no new exposure — it is the standard bootstrap-admin recovery
  model. The printed password may however be captured by log shipping
  (docker logs, journald); treat it as temporary and change it right after
  signing in. See `docs/FREE_MODE.md`.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.{ApiKey, SignInThrottle, User}

  # Single source of truth for the bootstrap admin's seeded address —
  # priv/repo/seeds.exs creates the account with this email, and
  # Preparations.FreeModeAdminSignIn compares against it to decide whether the
  # Free-mode `admin` alias is still safe to keep alive once a licence grants
  # `multi_user` (see `seeded_email/0`).
  @seeded_email "admin@example.com"

  @doc """
  The login email `priv/repo/seeds.exs` gives the bootstrap super admin on a
  fresh installation.

  `Preparations.FreeModeAdminSignIn` uses this to decide whether the Free-mode
  `admin` alias is still safe to keep accepting once a licence grants
  `multi_user`: the alias keeps resolving to the super admin only while the
  stored address still matches this value. The moment it is changed — from
  Settings → Security through `User`'s `:change_email`, or from the admin
  user page's inline edit through the primary `:update` — `admin` stops being
  special: it just becomes an ordinary, non-matching login and normal email
  sign-in takes over for every account, including this one.
  """
  @spec seeded_email() :: String.t()
  def seeded_email, do: @seeded_email

  @doc """
  Returns the primary super-admin user: the oldest ENABLED super admin.
  Disabled accounts are never returned — in Free mode this is the user the
  `admin` login resolves to, and a disabled account must not become
  signable-in (or resettable) through it.
  """
  @spec super_admin() :: {:ok, User.t()} | {:error, term()}
  def super_admin do
    # Kept as its own limit(1) read rather than `hd(super_admins())`: this
    # runs on every Free-mode sign-in attempt and every sign-in page mount,
    # both reachable before authentication.
    enabled_super_admins_query()
    |> Ash.Query.limit(1)
    |> read_super_admins("the super-admin user")
    |> case do
      {:ok, [user]} -> {:ok, user}
      {:ok, []} -> {:error, :no_super_admin}
      {:error, _error} = error -> error
    end
  end

  @doc """
  Returns every ENABLED super admin, in the order `super_admin/0` resolves
  them — the head is the account Free-mode `admin` signs in as. Seeded
  installations can hold several super admins with an identical `inserted_at`
  (same seed transaction), so the `id` tiebreak, not creation order, decides
  which one wins: never assume a single obvious admin.
  """
  @spec super_admins() :: {:ok, [User.t()]} | {:error, term()}
  def super_admins do
    read_super_admins(enabled_super_admins_query(), "the enabled super admins")
  end

  defp all_super_admins do
    read_super_admins(super_admins_query(), "the super-admin accounts")
  end

  defp super_admins_query do
    User
    |> Ash.Query.filter(is_super_admin == true)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
  end

  defp enabled_super_admins_query do
    Ash.Query.filter(super_admins_query(), disabled != true)
  end

  defp read_super_admins(query, described_as) do
    case Ash.read(query, authorize?: false) do
      {:ok, users} ->
        {:ok, users}

      {:error, error} ->
        Logger.error("Failed to look up #{described_as}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  True while the installation is unclaimed: the bootstrap super admin still
  carries `setup_pending` (the seeds create it that way; the first visit to
  `/setup` claims the install by setting a password). Errors count as claimed
  — a DB hiccup must not reopen the setup window.
  """
  @spec setup_pending?() :: boolean()
  def setup_pending? do
    case super_admin() do
      {:ok, user} -> user.setup_pending
      {:error, _reason} -> false
    end
  end

  @doc """
  Mints an API key for an enabled super admin and prints it once: how a
  script or the command-line client gets its first key from an
  installation nobody has signed in to yet (`alternera login` needs a
  password; this needs shell access to the server, which already owns the
  installation).

      bin/alternera_proxy rpc "AlterneraProxy.Admin.mint_api_key()"
      bin/alternera_proxy rpc "AlterneraProxy.Admin.mint_api_key(\\"admin@example.com\\", 7)"

  The email is required once more than one super admin exists, as for
  `reset_admin_password/1`. The key is a `super_admin` key named
  `alternera cli (console)` that expires after `days` (default 30, at most
  365). Returns `{:ok, plaintext}` or `{:error, reason}`.
  """
  @spec mint_api_key(String.t() | nil, pos_integer()) :: {:ok, String.t()} | {:error, term()}
  def mint_api_key(email \\ nil, days \\ 30)

  def mint_api_key(_email, days) when not is_integer(days) or days < 1 or days > 365 do
    IO.puts("days must be a whole number from 1 to 365")
    {:error, :invalid_days}
  end

  def mint_api_key(nil, days) do
    case super_admins() do
      {:ok, [user]} ->
        do_mint(user, days)

      {:ok, []} ->
        Logger.error("API key mint failed: no enabled super admin exists")
        IO.puts("No enabled super-admin user exists.")
        {:error, :no_super_admin}

      {:ok, users} ->
        Logger.warning("API key mint needs an email: #{length(users)} super admins exist")
        IO.puts("More than one super admin exists; name one:\n\n#{listing(users)}")
        {:error, :ambiguous}

      {:error, _reason} = error ->
        IO.puts("Could not read the super admins; see logs/error.log.")
        error
    end
  end

  def mint_api_key(email, days) when is_binary(email) do
    case find_super_admin(String.trim(email)) do
      {:ok, %User{disabled: false} = user} ->
        do_mint(user, days)

      {:ok, %User{}} ->
        Logger.error("API key mint refused: super admin #{email} is disabled")
        IO.puts("That super admin is disabled.")
        {:error, :disabled}

      {:error, :not_found} ->
        Logger.error("API key mint failed: no super admin with email #{email}")
        IO.puts("No super admin with that email.")
        {:error, :not_found}

      {:error, _error} = error ->
        IO.puts("Could not read the super admins; see logs/error.log.")
        error
    end
  end

  defp do_mint(user, days) do
    attrs = %{
      user_id: user.id,
      name: "alternera cli (console)",
      role: :super_admin,
      expires_at: DateTime.add(DateTime.utc_now(), days * 86_400, :second)
    }

    case ApiKey.create(attrs, authorize?: false) do
      {:ok, key} ->
        Logger.info("Minted a console API key for super admin #{user.id}")

        IO.puts("""

        API key for #{user.email} (super admin, expires in #{days} days):

          #{key.__metadata__[:plaintext_api_key]}

        It is shown once. Use it with: alternera context add <name> --url <url> --token <key>
        """)

        {:ok, key.__metadata__[:plaintext_api_key]}

      {:error, error} ->
        Logger.error("API key mint failed for #{user.id}: #{inspect(error)}")
        IO.puts("Could not create the API key; see logs/error.log.")
        {:error, error}
    end
  end

  @doc """
  Resets a super admin's password to a freshly generated one and prints it.

  Pass the account's email to choose which super admin is reset. Without one,
  the reset only proceeds when the installation has a single super admin —
  with several there is no safe default (resetting the wrong one leaves the
  operator unable to sign in and none the wiser), so the candidates are
  printed and `{:error, :ambiguous_super_admin}` is returned. That guard
  covers disabled accounts too: with no enabled super admin left, several
  disabled ones still have to be named.

  A named account that is disabled is re-enabled only when no enabled super
  admin remains (the lockout escape hatch); otherwise the reset is refused
  with `{:error, :super_admin_disabled}` rather than silently re-activating
  an offboarded admin. An email matching no super admin returns
  `{:error, :unknown_super_admin_email}`.

  All of the user's existing sessions and tokens are revoked — the
  `log_out_everywhere` add-on applies on every password change.
  """
  @spec reset_admin_password(String.t() | nil) :: {:ok, User.t()} | {:error, term()}
  def reset_admin_password(email \\ nil)

  def reset_admin_password(nil) do
    case super_admins() do
      {:ok, [user]} ->
        do_reset(user)

      {:ok, []} ->
        rescue_disabled_super_admin()

      {:ok, users} ->
        report_ambiguous(users)

      {:error, _reason} = error ->
        error
    end
  end

  def reset_admin_password(email) when is_binary(email) do
    target = String.trim(email)

    case find_super_admin(target) do
      {:ok, %User{disabled: false} = user} ->
        do_reset(user)

      {:ok, %User{} = user} ->
        reset_disabled(user)

      {:error, :not_found} ->
        report_unknown_email(target)

      {:error, _error} = error ->
        error
    end
  end

  defp find_super_admin(target) do
    super_admins_query()
    |> Ash.Query.filter(email == ^target)
    |> Ash.Query.limit(1)
    |> read_super_admins("super admin #{target}")
    |> case do
      {:ok, [user]} -> {:ok, user}
      {:ok, []} -> {:error, :not_found}
      {:error, _error} = error -> error
    end
  end

  # Escape hatch: sign-in and the normal reset path only consider ENABLED
  # super admins, so a disabled sole admin (e.g. self-disabled through an
  # API integration) would otherwise be a permanent lockout. Shell access
  # already owns the installation, so the console may re-enable. Reached only
  # when no ENABLED super admin exists, and several disabled ones still need
  # naming — re-enabling is an identity change, not a coin flip.
  defp rescue_disabled_super_admin do
    case all_super_admins() do
      {:ok, [user]} ->
        enable_and_reset(user)

      {:ok, []} ->
        Logger.error("Admin password reset failed: no super-admin user exists")

        IO.puts(
          "No super-admin user exists. Run the seeds to create one (mix run priv/repo/seeds.exs)."
        )

        {:error, :no_super_admin}

      {:ok, users} ->
        report_ambiguous(users)

      {:error, _error} = error ->
        error
    end
  end

  # A named account that is disabled is only re-enabled when it is the way
  # back in. While another super admin is still enabled the installation is
  # not locked out, and re-activating an offboarded admin here would be a
  # silent privilege change — worse, if its row sorts first it also takes
  # over the Free-mode `admin` login from the account using it today.
  defp reset_disabled(user) do
    case super_admins() do
      {:ok, []} ->
        enable_and_reset(user)

      {:ok, [_ | _] = enabled} ->
        Logger.warning("Refused console reset of disabled super admin #{user.id}")

        IO.puts("""

        #{user.email} is a DISABLED super admin, and this installation still has
        an enabled one, so the console will not re-activate it:

        #{listing(enabled)}

        Re-enable #{user.email} from the admin UI first, then reset it. No password
        was changed.
        """)

        {:error, :super_admin_disabled}

      {:error, _error} = error ->
        error
    end
  end

  defp enable_and_reset(user) do
    Logger.warning("Console reset: re-enabling disabled super admin #{user.id}")

    user
    |> Ash.Changeset.for_update(:update_admin_status, %{disabled: false}, authorize?: false)
    |> Ash.update()
    |> case do
      {:ok, user} ->
        IO.puts("NOTE: the super-admin account was disabled; it has been re-enabled.")
        do_reset(user)

      {:error, error} ->
        Logger.error("Failed to re-enable disabled super admin #{user.id}: #{inspect(error)}")
        IO.puts("Failed to re-enable the disabled super-admin account: #{inspect(error)}")
        {:error, error}
    end
  end

  defp report_ambiguous([example | _rest] = users) do
    Logger.warning("Admin password reset needs an email: #{length(users)} super admins exist")

    IO.puts("""

    This installation has #{length(users)} super-admin accounts, so there is no safe
    default — re-run with the email of the account you sign in with:

    #{listing(users)}

      mix alternera_proxy.reset_admin_password #{example.email}
      bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password(\\"#{example.email}\\")"

    No password was changed.
    """)

    {:error, :ambiguous_super_admin}
  end

  defp report_unknown_email(email) do
    Logger.error("Admin password reset failed: no super admin with email #{email}")

    # Lists DISABLED accounts too: an operator hunting for the right address
    # after a typo is often looking for exactly the account that fell out of
    # the enabled set.
    known =
      case all_super_admins() do
        {:ok, [_ | _] = users} -> listing(users)
        _other -> "  (none)"
      end

    IO.puts("""

    No super-admin account with the email #{email}. Super admins:

    #{known}

    No password was changed.
    """)

    {:error, :unknown_super_admin_email}
  end

  defp listing(users) do
    free_mode_admin_id =
      case super_admin() do
        {:ok, %User{id: id}} -> id
        {:error, _reason} -> nil
      end

    Enum.map_join(users, "\n", fn user ->
      marker =
        cond do
          user.id == free_mode_admin_id -> "  <- Free-mode \"admin\" signs in as this account"
          user.disabled -> "  (disabled)"
          true -> ""
        end

      "  #{user.email}#{marker}"
    end)
  end

  defp do_reset(user) do
    password = generate_password()

    user
    |> Ash.Changeset.for_update(:console_reset_password, %{password: password}, authorize?: false)
    |> Ash.update()
    |> case do
      {:ok, user} ->
        # An operator resetting the password from the console must not then
        # wait out a sign-in delay someone else's failed guesses built up.
        SignInThrottle.clear_all()
        print_success(user, password)
        {:ok, user}

      {:error, error} ->
        Logger.error("Admin password reset failed for user #{user.id}: #{inspect(error)}")
        IO.puts("Password reset failed: #{inspect(error)}")
        {:error, error}
    end
  end

  defp print_success(user, password) do
    IO.puts("""

    =====================================
    Admin password reset!

    Sign in at /sign-in with:
    #{identity_lines(user)}
      Password: #{password}

    All existing sessions for this user have been signed out.
    A new password must be set at first sign-in.
    =====================================
    """)
  end

  # A console task cannot know which mode the SERVER runs in (its own env may
  # differ, e.g. the server was started with ALTERNERA_PROXY_PRO=true and the
  # task without it), so both login identifiers are
  # printed rather than guessed.
  # The Free-mode `admin` username is only claimed for the account it actually
  # resolves to — with several super admins it resolves to exactly one, and
  # promising it for the others sends the operator to a sign-in that cannot
  # work.
  defp identity_lines(user) do
    case super_admin() do
      {:ok, %User{id: id}} when id == user.id ->
        admin_identity_line(user)

      {:ok, %User{} = other} ->
        """
          Email: #{user.email}
          NOTE: the "admin" username signs in as #{other.email}, NOT this account.
                Reset that account instead if that is the login you meant.\
        """

      {:error, _reason} ->
        "  Email: #{user.email}"
    end
  end

  # `admin` is NOT only a Free-mode login any more: it also resolves on a
  # licensed installation while this account is still on the seeded address,
  # so that licensing an installation set up without a key does not move the
  # login out from under the operator (`Preparations.FreeModeAdminSignIn`).
  # The mode cannot be known from here, but the address can, so say which of
  # the two situations the operator is actually in rather than labelling
  # `admin` "Free mode" and sending someone on a licensed installation to a
  # login they will wrongly believe is unavailable.
  defp admin_identity_line(%User{} = user) do
    if String.downcase(to_string(user.email)) == String.downcase(seeded_email()) do
      "  Username: admin — or Email: #{user.email} if this installation is licensed"
    else
      "  Username: admin (Free mode) — or Email: #{user.email} (licensed)"
    end
  end

  defp generate_password do
    :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
  end
end
