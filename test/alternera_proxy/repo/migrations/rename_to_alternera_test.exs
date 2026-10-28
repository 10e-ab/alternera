defmodule AlterneraProxy.Repo.Migrations.RenameToAlterneraTest do
  @moduledoc """
  The data migration that follows the product rename
  (`priv/repo/migrations/20261028180000_rename_to_alternera.exs`): Oban jobs
  written under the old module prefix name the renamed workers in every
  state, other workers are left alone, and the mail sender name changes
  only where it is still the old default.
  """
  # async: false — the migration rewrites every row of `oban_jobs` and alters
  # a column default of `installation_settings`.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Repo

  Code.require_file("priv/repo/migrations/20261028180000_rename_to_alternera.exs")
  @migration AlterneraProxy.Repo.Migrations.RenameToAlternera

  @old @migration.names().old
  @new @migration.names().new

  defp insert_job(worker, state) do
    %{rows: [[id]]} =
      Repo.query!(
        "INSERT INTO oban_jobs (worker, args, state, queue) VALUES ($1, '{}', $2, 'maintenance') RETURNING id",
        [worker, state]
      )

    id
  end

  defp worker(id) do
    %{rows: [[worker]]} = Repo.query!("SELECT worker FROM oban_jobs WHERE id = $1", [id])
    worker
  end

  defp put_sender_name(name) do
    Repo.query!(
      """
      INSERT INTO installation_settings (id, email_sender_name) VALUES ('installation', $1)
      ON CONFLICT (id) DO UPDATE SET email_sender_name = EXCLUDED.email_sender_name
      """,
      [name]
    )
  end

  defp sender_name do
    %{rows: [[name]]} =
      Repo.query!("SELECT email_sender_name FROM installation_settings WHERE id = 'installation'")

    name
  end

  defp sender_name_default do
    %{rows: [[default]]} =
      Repo.query!("""
      SELECT column_default FROM information_schema.columns
      WHERE table_name = 'installation_settings' AND column_name = 'email_sender_name'
      """)

    default
  end

  test "renames the worker of old jobs in every state and leaves other workers alone" do
    jobs =
      for state <- ~w(available scheduled retryable executing completed discarded cancelled) do
        {state, insert_job("#{@old.module}.Workers.DataCleanupWorker", state)}
      end

    current = insert_job("#{@new.module}.Workers.ProbeScheduler", "available")
    foreign = insert_job("Oban.Pro.Workers.Chunk", "available")
    # Not the prefix: only a module path that starts with it is the old name.
    lookalike = insert_job("#{@old.module}Extras.Worker", "available")

    :ok = @migration.rewrite(Repo, @old, @new)

    for {state, id} <- jobs do
      assert worker(id) == "#{@new.module}.Workers.DataCleanupWorker", "state #{state}"
    end

    assert worker(current) == "#{@new.module}.Workers.ProbeScheduler"
    assert worker(foreign) == "Oban.Pro.Workers.Chunk"
    assert worker(lookalike) == "#{@old.module}Extras.Worker"

    # Running it again changes nothing.
    :ok = @migration.rewrite(Repo, @old, @new)
    assert worker(current) == "#{@new.module}.Workers.ProbeScheduler"
  end

  test "the down direction puts the old worker names back" do
    id = insert_job("#{@new.module}.Workers.DataCleanupWorker", "scheduled")

    :ok = @migration.rewrite(Repo, @new, @old)

    assert worker(id) == "#{@old.module}.Workers.DataCleanupWorker"
  end

  test "rewrites the mail sender name only while it is the old default, and the column default" do
    put_sender_name(@old.name)

    :ok = @migration.rewrite(Repo, @old, @new)

    assert sender_name() == @new.name
    assert sender_name_default() =~ @new.name

    put_sender_name("Acme Test Proxy")

    :ok = @migration.rewrite(Repo, @old, @new)

    assert sender_name() == "Acme Test Proxy"
  end
end
