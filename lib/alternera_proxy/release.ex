defmodule AlterneraProxy.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.SSL],
    exports: :all

  @app :alternera_proxy

  alias AlterneraProxy.SSL.TenantCaKeyMigration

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
