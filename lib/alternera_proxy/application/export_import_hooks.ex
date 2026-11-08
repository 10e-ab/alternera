defmodule AlterneraProxy.Application.ExportImportHooks do
  @moduledoc """
  The implementation of `AlterneraProxy.ExportImport.Hooks`: what `Mcp`
  answers for `ExportImport`. It sits in the composition root because
  `ExportImport` may not name `Mcp`, which depends on it.
  """

  @behaviour AlterneraProxy.ExportImport.Hooks

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Mcp.RecipeCheck

  @impl true
  defdelegate context_overrides(tenant_id), to: ContextOverrides, as: :list

  @impl true
  def import_context_overrides(overrides, tenant_id, actor),
    do: ContextOverrides.import(tenant_id, overrides, actor)

  @impl true
  defdelegate import_recipe_create(attrs, tenant_id, actor),
    to: RecipeCheck,
    as: :import_create

  @impl true
  defdelegate import_recipe_replace(recipe, attrs, actor),
    to: RecipeCheck,
    as: :import_replace
end
