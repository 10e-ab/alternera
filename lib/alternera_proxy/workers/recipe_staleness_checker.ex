defmodule AlterneraProxy.Workers.RecipeStalenessChecker do
  @moduledoc """
  Re-runs the check of every tenant recipe (`Pipelines.Recipe`), so a
  recipe whose test no longer passes leaves the search, and one that
  passes again comes back.

  A recipe's test can start failing without the recipe changing: a
  plugin changes with a deploy, a tenant setting changes, or a stored
  pipeline of the tenant now takes the test's request first. The cron
  (`RECIPE_STALENESS_CRON`, daily by default) enqueues the fan-out:

    * `%{}`: one job per tenant that has recipes;
    * `%{"tenant_id" => id}`: `Mcp.RecipeCheck.recheck_tenant/1`, which
      runs each recipe's check as the system actor and writes `stale`,
      `stale_reason` and `checked_at` through `:record_check`.

  The check lives in the MCP layer, which the `Workers` boundary may not
  call (MCP depends on it), so this module is a boundary of its own.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.Mcp],
    exports: :all

  # A unit tuple: a bare integer is seconds (see `CronUniquenessTest`).
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: {55, :minutes}]

  require Logger
  import Ecto.Query, only: [from: 2]

  alias AlterneraProxy.Mcp.RecipeCheck
  alias AlterneraProxy.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id}}) when is_binary(tenant_id) do
    case RecipeCheck.recheck_tenant(tenant_id) do
      {:ok, counts} ->
        Logger.info(
          "Checked #{counts.checked} recipes of tenant #{tenant_id}; #{counts.stale} are stale"
        )

        :ok

      # Logged where the read failed; the job is retried.
      {:error, error} ->
        {:error, error}
    end
  end

  def perform(%Oban.Job{}) do
    case tenants_with_recipes() do
      {:ok, tenant_ids} ->
        tenant_ids
        |> Enum.map(&new(%{tenant_id: &1}))
        |> insert_all()

      {:error, error} ->
        Logger.error("Could not list the tenants with recipes: #{inspect(error)}")
        {:error, error}
    end
  end

  defp tenants_with_recipes do
    {:ok,
     Repo.all(
       from(recipe in "pipeline_recipes",
         distinct: true,
         select: type(recipe.tenant_id, Ecto.UUID)
       )
     )}
  rescue
    error -> {:error, error}
  end

  defp insert_all([]), do: :ok

  defp insert_all(jobs) do
    inserted = Oban.insert_all(jobs)
    Logger.info("Queued #{length(inserted)} recipe staleness check jobs")
    :ok
  rescue
    error ->
      Logger.error("Could not queue the recipe staleness checks: #{Exception.message(error)}")
      {:error, :failed_to_queue}
  end
end
