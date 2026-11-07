defmodule AlterneraProxy.Application.ExportImportHooks do
  @moduledoc """
  The implementation of `AlterneraProxy.ExportImport.Hooks`: what `Mcp`
  answers for `ExportImport`. It sits in the composition root because
  `ExportImport` may not name `Mcp`, which depends on it.
  """

  @behaviour AlterneraProxy.ExportImport.Hooks

  alias AlterneraProxy.Mcp.RecipeCheck

  @impl true
  defdelegate import_recipe_create(attrs, tenant_id, actor),
    to: RecipeCheck,
    as: :import_create

  @impl true
  defdelegate import_recipe_replace(recipe, attrs, actor),
    to: RecipeCheck,
    as: :import_replace
end
