defmodule Mix.Tasks.ReactiveProxy.ResetAdminPassword do
  @shortdoc "Resets the admin password and prints the new one"

  @moduledoc """
  Resets the super admin's password to a freshly generated one and prints it.

      mix reactive_proxy.reset_admin_password

  Starts only the repo (not the full application), so it is safe to run while
  the server is running. For compiled releases use:

      # server running:
      bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"

      # server stopped:
      bin/reactive_proxy eval "ReactiveProxy.Release.reset_admin_password()"
  """

  use Mix.Task

  @requirements ["app.config"]

  @impl Mix.Task
  def run(_args) do
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:bcrypt_elixir)

    case ReactiveProxy.Repo.start_link(pool_size: 2) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    case ReactiveProxy.Admin.reset_admin_password() do
      {:ok, _user} -> :ok
      {:error, _reason} -> exit({:shutdown, 1})
    end
  end
end
