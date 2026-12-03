defmodule Alternera.Repo.Migrations.RenameDropProxy do
  @moduledoc """
  The stored data that still names the product as "Alternera Proxy" after
  the rename to "Alternera" (`scripts/rename_drop_proxy.sh` leaves this
  file alone: it has to spell the old names).

  * `oban_jobs.worker` holds the worker module as a string, so a job
    written before the deploy (scheduled, retryable, snoozed, or finished
    and still listed) would name a module that no longer exists. Every row
    is rewritten, whatever its state. Cron entries register again from
    `config/runtime.exs` at boot.
  * `installation_settings.email_sender_name` defaulted to the old product
    name. The column default follows the new one, and the value is
    rewritten only where it is still exactly the old default: a name the
    operator chose stays.

  Compiled pipeline and test modules are not rewritten here: their stored
  bytecode calls the old modules, so `Alternera.Matching.semantics_version/0`
  went up instead and each tenant recompiles.
  """

  use Ecto.Migration

  @old %{module: "AlterneraProxy", name: "Alternera Proxy"}
  @new %{module: "Alternera", name: "Alternera"}

  def up, do: rewrite(repo(), @old, @new)

  def down, do: rewrite(repo(), @new, @old)

  @doc """
  Rewrites the stored names from `from` to `to`. Public so a test can run it
  against the sandboxed repo; running it twice changes nothing the second
  time.
  """
  def rewrite(repo, from, to) do
    repo.query!(
      """
      UPDATE oban_jobs
      SET worker = $2 || substr(worker, length($1) + 1)
      WHERE starts_with(worker, $1)
      """,
      [from.module <> ".", to.module <> "."]
    )

    # A literal: DDL takes no parameters, and the value is one of the two above.
    repo.query!(
      "ALTER TABLE installation_settings ALTER COLUMN email_sender_name SET DEFAULT '#{to.name}'"
    )

    repo.query!(
      "UPDATE installation_settings SET email_sender_name = $2 WHERE email_sender_name = $1",
      [from.name, to.name]
    )

    :ok
  end

  @doc false
  def names, do: %{old: @old, new: @new}
end
