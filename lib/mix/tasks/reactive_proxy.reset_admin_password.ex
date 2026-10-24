defmodule Mix.Tasks.ReactiveProxy.ResetAdminPassword do
  @shortdoc "Resets the admin password and prints the new one"

  @moduledoc """
  Resets a super admin's password to a freshly generated one and prints it.

      mix reactive_proxy.reset_admin_password
      mix reactive_proxy.reset_admin_password admin@example.com
      mix reactive_proxy.reset_admin_password --email admin@example.com

  The email picks which super admin is reset, and is required once the
  installation has more than one — the accounts are listed and nothing is
  changed until one is named.

  Starts only the repo (not the full application), so it is safe to run while
  the server is running. For compiled releases use:

      # server running:
      bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"

      # server stopped:
      bin/reactive_proxy eval "ReactiveProxy.Release.reset_admin_password()"
  """

  use Boundary, classify_to: ReactiveProxy

  use Mix.Task

  @requirements ["app.config"]

  @impl Mix.Task
  def run(args) do
    email = parse_email!(args)

    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:bcrypt_elixir)

    case ReactiveProxy.Repo.start_link(pool_size: 2) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    case ReactiveProxy.Admin.reset_admin_password(email) do
      {:ok, _user} -> :ok
      {:error, _reason} -> exit({:shutdown, 1})
    end
  end

  # Bad arguments abort rather than degrading to the no-email path: an
  # unset shell variable (`--email $MISSING`) or a truncated flag would
  # otherwise silently reset whichever account the sort happens to pick.
  defp parse_email!(args) do
    case OptionParser.parse(args, strict: [email: :string]) do
      {opts, [], []} ->
        opts[:email]

      {[], [email], []} ->
        email

      {_opts, _positional, [_ | _] = invalid} ->
        Mix.raise(
          "Invalid option: #{Enum.map_join(invalid, ", ", fn {switch, _value} -> switch end)}. " <>
            "Usage: mix reactive_proxy.reset_admin_password [EMAIL | --email EMAIL]"
        )

      {_opts, _positional, _invalid} ->
        Mix.raise(
          "Expected at most one account email. " <>
            "Usage: mix reactive_proxy.reset_admin_password [EMAIL | --email EMAIL]"
        )
    end
  end
end
