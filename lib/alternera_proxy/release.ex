defmodule AlterneraProxy.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.SSL],
    exports: :all

  require Logger

  @app :alternera_proxy

  # Beyond the repos': what the services in `start_seed_services/0` run on, and
  # the password hash of the seeded admin.
  @seed_apps [:logger, :cloak, :phoenix_pubsub, :bcrypt_elixir, :ash]

  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.SSL.CertificateManager
  alias AlterneraProxy.SSL.TenantCaKeyMigration

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    # The resource packages' migrations, after the core's, each into its own
    # schema (spec 069). Never a drop: a package that left the build keeps
    # its tables.
    unless Enum.empty?(AlterneraProxy.Resources.Registry.domains()) do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(AlterneraProxy.Resource.Repo, fn _ ->
          AlterneraProxy.Resources.Migrator.migrate_all()
        end)
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Seeds a fresh install: `bin/seed` calls this. Run `migrate/0` first.

  This does not start the application, so it can run beside a live node without
  taking its ports. Provisioning the default tenant's CA reaches past the repos,
  so `start_seed_services/0` starts what that path needs. Raises on a failure,
  so a scripted install exits non-zero.
  """
  def seed do
    load_app()
    start_seed_services()

    seed_script = Path.join([:code.priv_dir(@app), "repo", "seeds.exs"])

    if File.exists?(seed_script) do
      IO.puts("Running seed script...")
      run_seed_script(seed_script)
      IO.puts("Seed script completed!")
    else
      Logger.error("No seed script found at #{seed_script}")
      raise "No seed script found at #{seed_script}"
    end
  end

  # The part of `AlterneraProxy.Application` that `GenerateTenantCa` reaches:
  # the Vault encrypts the CA key; activating the CA refreshes the settings
  # cache, drops the tenant's leaves from the cache table and broadcasts both.
  # Those last steps are best effort, so a missing service here is an error in
  # the log rather than a crash.
  defp start_seed_services do
    ensure_repos!()
    Enum.each(@seed_apps, &start_app/1)

    SettingsCache.init_cache()
    CertificateManager.init()

    children = [
      AlterneraProxy.Vault,
      {Phoenix.PubSub, name: AlterneraProxy.PubSub},
      SettingsCache
    ]

    case Supervisor.start_link(children, strategy: :one_for_one) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to start the services the seeds need: #{inspect(reason)}")
        raise "Failed to start the services the seeds need: #{inspect(reason)}"
    end
  end

  defp start_app(app) do
    case Application.ensure_all_started(app) do
      {:ok, _started} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to start #{app} for the seeds: #{inspect(reason)}")
        raise "Failed to start #{app} for the seeds: #{inspect(reason)}"
    end
  end

  defp run_seed_script(seed_script) do
    Code.eval_file(seed_script)
  rescue
    error ->
      Logger.error("Seeding failed: #{Exception.format(:error, error, __STACKTRACE__)}")
      reraise error, __STACKTRACE__
  end

  @doc """
  Resets a super admin's password and prints the new one. For use with a
  STOPPED release via `bin/alternera_proxy eval
  "AlterneraProxy.Release.reset_admin_password()"`. When the server is running,
  use `bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password()"`
  instead.

  Takes the same optional account email as `AlterneraProxy.Admin.reset_admin_password/1`,
  which is required once more than one super admin exists.
  """
  def reset_admin_password(email \\ nil) do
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

    case AlterneraProxy.Admin.reset_admin_password(email) do
      {:ok, _user} ->
        :ok

      {:error, reason} ->
        # Raise so `bin/alternera_proxy eval` exits non-zero — scripted
        # recovery must be able to detect failure.
        raise "Admin password reset failed: #{inspect(reason)}"
    end
  end

  @doc """
  Mints a super admin's API key and prints it once
  (`AlterneraProxy.Admin.mint_api_key/2`), for a STOPPED release:
  `bin/alternera_proxy eval "AlterneraProxy.Release.mint_api_key()"`. With
  the server running use `bin/alternera_proxy rpc
  "AlterneraProxy.Admin.mint_api_key()"`.
  """
  def mint_api_key(email \\ nil, days \\ 30) do
    load_app()

    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    for repo <- repos() do
      case repo.start_link(pool_size: 2) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end

    case AlterneraProxy.Admin.mint_api_key(email, days) do
      {:ok, _key} -> :ok
      {:error, reason} -> raise "API key mint failed: #{inspect(reason)}"
    end
  end

  @doc """
  Reports the state of every tenant CA private key without writing anything.

  Use this first on any instance. A release ships no `scripts/*.exs`, so this is
  the production equivalent of `scripts/recover_tenant_ca_keys.exs`:

      bin/alternera_proxy rpc "AlterneraProxy.Release.ca_key_status()"

  `rpc` runs inside the already-started node. `eval` also works and starts just
  the repositories.
  """
  def ca_key_status do
    ensure_repos!()

    TenantCaKeyMigration.analyze()
    |> print_rows()

    :ok
  end

  @doc """
  Rewrites tenant CA private keys under the Cloak vault, recovering rows whose
  stored ciphertext no longer decrypts from the plaintext the interception path
  materialised on disk.

  Dry run by default — pass `apply: true` to write:

      bin/alternera_proxy rpc "AlterneraProxy.Release.recover_tenant_ca_keys()"
      bin/alternera_proxy rpc "AlterneraProxy.Release.recover_tenant_ca_keys(apply: true)"

  Every write is gated on the on-disk key's RSA modulus matching that row's own
  certificate; a row that fails the check, or whose plaintext is gone, is
  reported and left untouched. Raises when rows were refused, so a scripted run
  exits non-zero.
  """
  def recover_tenant_ca_keys(opts \\ []) do
    ensure_repos!()

    summary = TenantCaKeyMigration.recover(opts)
    print_rows(summary.rows)

    IO.puts(
      "\nhealthy=#{summary.healthy} recovered=#{summary.recovered} " <>
        "recoverable=#{summary.recoverable} refused=#{summary.refused}"
    )

    cond do
      summary.refused > 0 ->
        raise """
        #{summary.refused} tenant CA key(s) could neither be decrypted nor recovered from disk.
        Those tenants intercept only while their materialised ca-key.pem survives; clearing the
        SSL storage path drops them to HTTPS passthrough permanently. Recovery there means
        issuing a new CA and redistributing trust.
        """

      summary.recoverable > 0 ->
        IO.puts("\nRe-run with `apply: true` to write the #{summary.recoverable} row(s).")
        :ok

      true ->
        :ok
    end
  end

  defp print_rows([]), do: IO.puts("No tenant certificates carry a stored CA key.")

  defp print_rows(rows) do
    Enum.each(rows, fn row ->
      IO.puts("#{pad(row.state)} #{String.slice(row.id, 0, 8)} #{row.name}")
      if row.detail, do: IO.puts("         #{row.detail}")
    end)
  end

  defp pad(state), do: state |> Atom.to_string() |> String.upcase() |> String.pad_trailing(17)

  # Tolerates an already-running node so the same function works under `rpc`
  # (application started) and `eval` (nothing started).
  defp ensure_repos! do
    load_app()

    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    for repo <- repos() do
      case repo.start_link(pool_size: 2) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end

    :ok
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
