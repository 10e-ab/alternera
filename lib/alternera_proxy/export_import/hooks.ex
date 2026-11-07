defmodule AlterneraProxy.ExportImport.Hooks do
  @moduledoc """
  What `ExportImport` asks of `Mcp`, which sits above it: the contract, and
  the calls that go to it.

  A recipe (`Pipelines.Recipe`) is saved only after its check
  (`Mcp.RecipeCheck`), which runs its texts as `check_pipeline_text`
  does. `Mcp` depends on `ExportImport` (its export and import tools), so
  the importer does not name it. Each call goes to the implementation
  `config/config.exs` names under `:export_import_hooks`
  (`AlterneraProxy.Application.ExportImportHooks`), looked up when the
  hook runs.

  What a hook raises reaches its caller.
  """

  @doc """
  `Mcp.RecipeCheck.import_create/3`: an import's create of a recipe, which
  lands `stale` with the reason when its check fails.
  """
  @callback import_recipe_create(attrs :: map(), tenant_id :: String.t(), actor :: term()) ::
              {:ok, struct()} | {:error, term()}

  @doc """
  `Mcp.RecipeCheck.import_replace/3`: an import's Replace of a recipe the
  tenant has, kept `stale` with the reason when its check fails.
  """
  @callback import_recipe_replace(recipe :: struct(), attrs :: map(), actor :: term()) ::
              {:ok, struct()} | {:error, term()}

  @doc "See `c:import_recipe_create/3`."
  def import_recipe_create(attrs, tenant_id, actor),
    do: impl().import_recipe_create(attrs, tenant_id, actor)

  @doc "See `c:import_recipe_replace/3`."
  def import_recipe_replace(recipe, attrs, actor),
    do: impl().import_recipe_replace(recipe, attrs, actor)

  defp impl, do: Application.fetch_env!(:alternera_proxy, :export_import_hooks)
end
