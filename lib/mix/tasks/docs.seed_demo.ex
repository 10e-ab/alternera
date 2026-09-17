defmodule Mix.Tasks.Docs.SeedDemo do
  @shortdoc "Seeds the deterministic demo tenant used for user-guide screenshots"

  @moduledoc """
  Seeds the "Acme" demo tenant (`specs/039-user-guide-full/data-model.md` §
  Demo seed) used to take the user-guide screenshots — a tenant, two users, a
  handful of proxy users, 40 HTTP exchanges, a WebSocket session, routing
  rules, tests and a staleness finding, and one Observatory run per type. All
  names are invented (`Acme`, `*.example.com`); this is not real traffic.

      mix docs.seed_demo
      mix docs.seed_demo --force
      mix docs.seed_demo --help

  Idempotent: running it again does not duplicate rows.

  Refuses to run unless the configured database name contains "docs" (pass
  `--force` to override), so a slip of the finger cannot seed demo rows into
  a real installation's database. This check happens before the application
  (and therefore the database connection) starts.
  """

  use Mix.Task

  alias ReactiveProxy.DocsDemoSeed

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: [force: :boolean, help: :boolean]) do
      {opts, [], []} ->
        if opts[:help] do
          Mix.shell().info(@moduledoc)
        else
          opts[:force]
          |> guard_database!()
          |> seed!()
        end

      {_opts, _positional, invalid} ->
        Mix.raise("unknown arguments #{inspect(invalid)}\n\n" <> @moduledoc)
    end
  end

  # Checked before `app.start` — reading the static repo config does not
  # require a database connection, so a mistaken run against a real
  # installation is refused before it can touch that database at all.
  defp guard_database!(force?) do
    database = ReactiveProxy.Repo.config()[:database]

    if force? || (is_binary(database) and String.contains?(database, "docs")) do
      :ok
    else
      Mix.raise(
        "refusing to seed demo data into database #{inspect(database)}: " <>
          "its name does not contain \"docs\". Pass --force to override."
      )
    end
  end

  defp seed!(:ok) do
    Mix.Task.run("app.start")

    case DocsDemoSeed.run() do
      {:ok, summary} ->
        credentials = DocsDemoSeed.credentials()

        Mix.shell().info("Seeded demo tenant #{inspect(summary.tenant)}:")

        for {key, value} <- summary, key != :tenant do
          Mix.shell().info("  #{key}: #{value}")
        end

        Mix.shell().info("""

        Sign in as:
          email:    #{credentials.email}
          password: #{credentials.password}
        """)

      {:error, reason} ->
        Mix.raise("failed to seed demo data: #{inspect(reason)}")
    end
  end
end
