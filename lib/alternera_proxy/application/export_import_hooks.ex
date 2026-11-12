defmodule AlterneraProxy.Application.ExportImportHooks do
  @moduledoc """
  The implementation of `AlterneraProxy.ExportImport.Hooks`: what `Mcp`
  answers for `ExportImport`. It sits in the composition root because
  `ExportImport` may not name `Mcp`, which depends on it.
  """

  @behaviour AlterneraProxy.ExportImport.Hooks

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.ContextSwitch.Item
  alias AlterneraProxy.Assistant.MigrationGuides
  alias AlterneraProxy.Assistant.PluginNotes
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Mcp.RecipeCheck

  @impl true
  defdelegate context_overrides(tenant_id), to: ContextOverrides, as: :list

  @impl true
  def import_context_overrides(overrides, tenant_id, actor),
    do: ContextOverrides.import(tenant_id, overrides, actor)

  @impl true
  defdelegate context_switches(tenant_id), to: ContextOverrides, as: :list_switches

  @impl true
  def import_context_switches(off, tenant_id, actor),
    do: ContextOverrides.import_switches(tenant_id, off, actor)

  @impl true
  defdelegate context_switch_item?(item), to: Item, as: :valid?

  @impl true
  defdelegate context_switch_refusal(), to: Item, as: :refusal

  @impl true
  defdelegate guide_topics(tenant_id), to: MigrationGuides, as: :list

  @impl true
  def import_guide_topics(topics, tenant_id, actor),
    do: MigrationGuides.import(tenant_id, topics, actor)

  @impl true
  defdelegate plugin_notes(tenant_id), to: PluginNotes, as: :list

  @impl true
  def import_plugin_notes(notes, tenant_id, actor),
    do: PluginNotes.import(tenant_id, notes, actor, &PipelineGuide.note_room(tenant_id, &1))

  @impl true
  defdelegate import_recipe_create(attrs, tenant_id, actor),
    to: RecipeCheck,
    as: :import_create

  @impl true
  defdelegate import_recipe_replace(recipe, attrs, actor),
    to: RecipeCheck,
    as: :import_replace
end
