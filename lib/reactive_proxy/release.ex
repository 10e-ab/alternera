defmodule ReactiveProxy.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
  @app :reactive_proxy

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  def seed do
    load_app()

    # Start the app to ensure all services are available
    Application.load(@app)

    # Start dependencies needed for seeds
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto)
    {:ok, _} = Application.ensure_all_started(:telemetry)

    # Start the repos
    for repo <- repos() do
      {:ok, _} = repo.start_link(pool_size: 2)
    end

    # Run the seed script
    seed_script = Path.join([:code.priv_dir(@app), "repo", "seeds.exs"])

    if File.exists?(seed_script) do
      IO.puts("Running seed script...")
      Code.eval_file(seed_script)
      IO.puts("Seed script completed!")
    else
      IO.puts("No seed script found at #{seed_script}")
    end
  end

  @doc """
  Resets the super admin's password and prints the new one. For use with a
  STOPPED release via `bin/reactive_proxy eval
  "ReactiveProxy.Release.reset_admin_password()"`. When the server is running,
  use `bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"`
  instead.
  """
  def reset_admin_password do
    load_app()

    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:bcrypt_elixir)

    for repo <- repos() do
      case repo.start_link(pool_size: 2) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end

    case ReactiveProxy.Admin.reset_admin_password() do
      {:ok, _user} ->
        :ok

      {:error, reason} ->
        # Raise so `bin/reactive_proxy eval` exits non-zero — scripted
        # recovery must be able to detect failure.
        raise "Admin password reset failed: #{inspect(reason)}"
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
