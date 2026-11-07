defmodule AlterneraProxy.Pipelines.Recipes do
  @moduledoc """
  A tenant's recipes (`Pipelines.Recipe`) as the search reads them, and
  the cache that keeps them off the database.

  `for_tenant/1` is the tenant's recipes that are not stale, by title:
  one entry of the settings cache's table (`SettingsCache.get_recipes/1`).
  A miss reads them once and stores them; a write of a recipe drops the
  entry on this node (`Recipe`'s after-transaction hook), and the
  settings cache's full refresh drops every tenant's, which is how
  another node of a cluster sees a change: within
  `Settings.Defaults.settings_refresh_ms/0`.

  Saving a recipe runs its check first, which this domain cannot call:
  see `AlterneraProxy.Mcp.RecipeCheck`.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.SystemActor

  @doc """
  The tenant's recipes that are not stale, sorted by title: from the
  settings cache, or read and cached on a miss. A read that fails is
  logged and gives none (the search then has only the shipped ones).
  """
  @spec for_tenant(String.t() | nil) :: [Recipe.t()]
  def for_tenant(nil), do: []

  def for_tenant(tenant_id) do
    case SettingsCache.get_recipes(tenant_id) do
      {:ok, recipes} ->
        recipes

      :miss ->
        case read(tenant_id, Ash.Query.filter(Recipe, stale == false)) do
          {:ok, recipes} ->
            SettingsCache.put_recipes(tenant_id, recipes)
            recipes

          {:error, error} ->
            Logger.error(
              "Could not read the recipes of tenant #{tenant_id}; the search has none of " <>
                "them: #{inspect(error)}"
            )

            []
        end
    end
  end

  @doc """
  Every recipe of the tenant, stale ones included, sorted by title, read
  without authorization: for internal callers (the staleness worker, an
  export). A read that fails is logged and returned, so an export fails
  rather than leaving the recipes out.
  """
  @spec list(String.t()) :: {:ok, [Recipe.t()]} | {:error, term()}
  def list(tenant_id) do
    case read(tenant_id, Recipe) do
      {:ok, recipes} ->
        {:ok, recipes}

      {:error, error} ->
        Logger.error("Could not read the recipes of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "Drops the tenant's cached recipes on this node; the next read loads them again."
  @spec refresh(String.t() | nil) :: :ok
  def refresh(nil), do: :ok
  def refresh(tenant_id), do: SettingsCache.drop_recipes(tenant_id)

  defp read(tenant_id, query) do
    query
    |> Ash.Query.sort(title: :asc, id: :asc)
    |> Ash.read(tenant: tenant_id, actor: SystemActor.new(), authorize?: false)
  end
end
