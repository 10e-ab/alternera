defmodule ReactiveProxy.Admin do
  @moduledoc """
  Operator/console administration helpers.

  Password recovery (generates a new password and prints it to stdout):

      # Dev / source checkout (server may be running or stopped):
      mix reactive_proxy.reset_admin_password

      # Compiled release, server running:
      bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"

      # Compiled release, server stopped:
      bin/reactive_proxy eval "ReactiveProxy.Release.reset_admin_password()"

  Anyone with shell access to the server already owns the installation, so
  this adds no new exposure — it is the standard bootstrap-admin recovery
  model. The printed password may however be captured by log shipping
  (docker logs, journald); treat it as temporary and change it right after
  signing in. See `docs/FREE_MODE.md`.
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.Accounts.User

  @doc """
  Returns the primary super-admin user: the oldest ENABLED super admin.
  Disabled accounts are never returned — in Free mode this is the user the
  `admin` login resolves to, and a disabled account must not become
  signable-in (or resettable) through it.
  """
  @spec super_admin() :: {:ok, User.t()} | {:error, term()}
  def super_admin do
    User
    |> Ash.Query.filter(is_super_admin == true and disabled != true)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [user]} ->
        {:ok, user}

      {:ok, []} ->
        {:error, :no_super_admin}

      {:error, error} ->
        Logger.error("Failed to look up the super-admin user: #{inspect(error)}")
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
  Resets the super admin's password to a freshly generated one and prints it.

  All of the user's existing sessions and tokens are revoked — the
  `log_out_everywhere` add-on applies on every password change.
  """
  @spec reset_admin_password() :: {:ok, User.t()} | {:error, term()}
  def reset_admin_password do
    case super_admin() do
      {:ok, user} ->
        do_reset(user)

      {:error, :no_super_admin} ->
        rescue_disabled_super_admin()

      {:error, _reason} = error ->
        error
    end
  end

  # Escape hatch: sign-in and the normal reset path only consider ENABLED
  # super admins, so a disabled sole admin (e.g. self-disabled through an
  # API integration) would otherwise be a permanent lockout. Shell access
  # already owns the installation, so the console may re-enable.
  defp rescue_disabled_super_admin do
    User
    |> Ash.Query.filter(is_super_admin == true)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [user]} ->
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

      {:ok, []} ->
        Logger.error("Admin password reset failed: no super-admin user exists")

        IO.puts(
          "No super-admin user exists. Run the seeds to create one (mix run priv/repo/seeds.exs)."
        )

        {:error, :no_super_admin}

      {:error, error} ->
        Logger.error("Failed to look up a disabled super-admin user: #{inspect(error)}")
        {:error, error}
    end
  end

  defp do_reset(user) do
    password = generate_password()

    user
    |> Ash.Changeset.for_update(:console_reset_password, %{password: password}, authorize?: false)
    |> Ash.update()
    |> case do
      {:ok, user} ->
        print_success(user, password)
        {:ok, user}

      {:error, error} ->
        Logger.error("Admin password reset failed for user #{user.id}: #{inspect(error)}")
        IO.puts("Password reset failed: #{inspect(error)}")
        {:error, error}
    end
  end

  defp print_success(user, password) do
    # A console task cannot know which mode the SERVER runs in (its own env
    # may differ, e.g. dev defaults REACTIVE_PROXY_PRO=true while the server
    # was started free) — print both login identifiers instead of guessing.
    IO.puts("""

    =====================================
    Admin password reset!

    Sign in at /sign-in with:
      Username: admin (Free mode) — or Email: #{user.email} (Pro)
      Password: #{password}

    All existing sessions for this user have been signed out.
    A new password must be set at first sign-in.
    =====================================
    """)
  end

  defp generate_password do
    :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
  end
end
