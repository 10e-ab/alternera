defmodule AlterneraProxy.PluginFileCleanup do
  @moduledoc """
  Removes a tenant's stored step files (`Pipelines.PluginFile`) that
  nothing refers to (`Plugin.Provisional.Files`, "Removal").

  A file is kept while its digest appears anywhere in one of the
  tenant's:

    * pipelines (each row whole, so every step of every section);
    * pipeline versions (`pipelines_versions.changes`): every revision of
      a pipeline that exists, and those of a deleted one until
      `DeletedVersionPruner` drops them, which it does not while a release
      names the pipeline or a compiled version that can still run was
      compiled from it;
    * releases (each row whole: what a release froze);
    * editing drafts (each row whole, its log included): unsaved work;
    * recipes (`pipeline_text`, a pipeline written as text).

  The test reads every run of exactly 64 hex digits out of each row's
  text, one pass per table: a step pins a file by `sha256:<digest>`, and
  a digest showing up anywhere else (a log line, a note) only keeps a
  file longer, never removes one still used. A tenant with no file old
  enough to go is not scanned at all. Tests, mocks and spies hold no
  step settings, so none of them refers to a file.

  A file stored less than `@grace_hours` hours ago is kept whatever refers
  to it: an upload goes into the step before the editor's draft holds it,
  and an import stores its files before it writes the pipelines.

  It runs with each tenant's data cleanup (`Workers.DataCleanupWorker`),
  and at once through `Plugin.Provisional.Files.reclaim/1` when a new
  file does not fit the tenant's quota. A file removed under a step
  being edited at that moment (picked from the stored ones, not yet
  saved) makes the save refuse the step, naming the digest
  (`Pipelines.StoredFileRefs`): the file is uploaded again.
  """

  use Boundary, top_level?: true, deps: [AlterneraProxy], exports: :all

  require Logger

  alias AlterneraProxy.Repo

  @grace_hours 24

  # The tenant's files old enough to go: none, and nothing is scanned.
  @candidates_sql """
  SELECT 1 FROM plugin_files WHERE tenant_id = $1 AND inserted_at < $2 LIMIT 1
  """

  # Every digest each table's rows of the tenant hold, gathered in one
  # pass per table (a run of exactly 64 hex digits, as `sha256:<hex>` or
  # alone), then the old enough files none of them names. A pass per
  # table rather than per file: a tenant's version history is long.
  @sql """
  WITH refs AS (
    SELECT m[1] AS digest FROM pipelines t,
      regexp_matches(t::text, '(?<![0-9a-f])([0-9a-f]{64})(?![0-9a-f])', 'g') m
      WHERE t.tenant_id = $1
    UNION SELECT m[1] FROM pipelines_versions t,
      regexp_matches(t.changes::text, '(?<![0-9a-f])([0-9a-f]{64})(?![0-9a-f])', 'g') m
      WHERE t.tenant_id = $1
    UNION SELECT m[1] FROM pipeline_releases t,
      regexp_matches(t::text, '(?<![0-9a-f])([0-9a-f]{64})(?![0-9a-f])', 'g') m
      WHERE t.tenant_id = $1
    UNION SELECT m[1] FROM editing_drafts t,
      regexp_matches(t::text, '(?<![0-9a-f])([0-9a-f]{64})(?![0-9a-f])', 'g') m
      WHERE t.tenant_id = $1
    UNION SELECT m[1] FROM pipeline_recipes t,
      regexp_matches(t.pipeline_text, '(?<![0-9a-f])([0-9a-f]{64})(?![0-9a-f])', 'g') m
      WHERE t.tenant_id = $1
  )
  DELETE FROM plugin_files f
  WHERE f.tenant_id = $1
    AND f.inserted_at < $2
    AND NOT EXISTS (SELECT 1 FROM refs r WHERE r.digest = f.digest)
  RETURNING f.plugin_id, f.digest, f.size
  """

  @doc "How long a stored file is kept whatever refers to it, in hours."
  @spec grace_hours() :: pos_integer()
  def grace_hours, do: @grace_hours

  @doc """
  Removes the tenant's files nothing refers to, stored before `:now`
  (default the current time) less the grace period: `{:ok, %{removed:,
  bytes:}}`, or `{:error, message}` (logged).
  """
  @spec run(String.t(), keyword()) ::
          {:ok, %{removed: non_neg_integer(), bytes: non_neg_integer()}} | {:error, String.t()}
  def run(tenant_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    cutoff =
      now
      |> DateTime.add(-@grace_hours, :hour)
      |> DateTime.to_naive()
      |> NaiveDateTime.truncate(:microsecond)

    params = [Ecto.UUID.dump!(tenant_id), cutoff]

    with {:ok, %{rows: [_ | _]}} <- Repo.query(@candidates_sql, params),
         {:ok, %{rows: rows}} <- Repo.query(@sql, params, timeout: 60_000) do
      removed(tenant_id, rows)
    else
      {:ok, %{rows: []}} ->
        {:ok, %{removed: 0, bytes: 0}}

      {:error, error} ->
        Logger.error(
          "Could not remove tenant #{tenant_id}'s unreferenced files: #{inspect(error)}"
        )

        {:error, "the tenant's unreferenced files could not be removed"}
    end
  end

  defp removed(tenant_id, rows) do
    bytes = Enum.reduce(rows, 0, fn [_plugin, _digest, size], sum -> sum + size end)

    for [plugin_id, digest, size] <- rows do
      Logger.info(
        "Removed #{plugin_id} file sha256:#{digest} (#{size} bytes) of tenant #{tenant_id}: nothing refers to it"
      )
    end

    {:ok, %{removed: length(rows), bytes: bytes}}
  end
end
