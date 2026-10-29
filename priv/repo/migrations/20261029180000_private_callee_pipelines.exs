defmodule AlterneraProxy.Repo.Migrations.PrivateCalleePipelines do
  @moduledoc """
  Makes the pipelines that stood in for private ones private
  (`AlterneraProxy.Pipelines.Private`): before `[private]` existed, a
  pipeline meant only to be called was given a host under `callee.invalid`
  (`erp-sapi.callee.invalid`) that no client sends. Those hosts become
  `[private]`, which matches no request at all.

  Only hosts ending in `.callee.invalid` are rewritten: any other host,
  `.invalid` ones included, is one a client can still send in a Host
  header, so rewriting it would change what the pipeline matches.

  Plain SQL, past Ash, as `RestrictHostPatterns` writes: no PaperTrail
  version records the rewrite, and the row's next save records it. The
  row's `updated_at` moves, so an editor draft started from the old host
  is behind it (`Editing.Session`): a clean one is rebased onto
  `[private]`, one with unsaved changes is marked diverged, rather than a
  save writing the old host back. A tenant's compiled pipelines module
  keeps the old host until its next compilation, which changes nothing:
  no client sent that host. `down` puts back no host: the old one is not
  kept, and `[private]` stays a valid host after a rollback of this
  migration alone.

  Written by hand: a data migration.
  """

  use Ecto.Migration

  require Logger

  def up, do: make_private(repo())

  def down, do: :ok

  @doc """
  Runs the rewrite against `repo`. Public so a test can run it against the
  sandboxed repo. Returns how many pipelines it made private.
  """
  def make_private(repo) do
    %{num_rows: count} =
      repo.query!("""
      UPDATE pipelines
         SET host_pattern = '[private]',
             updated_at = (clock_timestamp() AT TIME ZONE 'utc')
       WHERE lower(trim(host_pattern)) LIKE '%.callee.invalid'
      """)

    Logger.info("PrivateCalleePipelines: #{count} pipeline(s) made private")
    count
  end
end
