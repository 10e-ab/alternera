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

  @doc """
  `Assistant.ContextOverrides.list/1`: the tenant's own texts for parts of
  what the assistant reads, for the settings export (format version 9).
  `Assistant` depends on `ExportImport`, so the exporter does not name it.
  """
  @callback context_overrides(tenant_id :: String.t()) ::
              {:ok, [struct()]} | {:error, term()}

  @doc """
  `Assistant.ContextOverrides.import/3`: writes an import's overrides,
  each `%{"part" => _, "text" => _, "shipped_hash" => _}`, as `actor`.
  """
  @callback import_context_overrides(
              overrides :: [map()],
              tenant_id :: String.t(),
              actor :: term()
            ) ::
              {:ok, non_neg_integer()} | {:error, String.t(), term()}

  @doc """
  `Assistant.ContextOverrides.list_switches/1`: the items the tenant
  turned off in what the assistant reads (`Assistant.ContextSwitch`), for
  the settings export (format version 10).
  """
  @callback context_switches(tenant_id :: String.t()) ::
              {:ok, [struct()]} | {:error, term()}

  @doc """
  `Assistant.ContextOverrides.import_switches/3`: makes an import's list
  of item keys the tenant's set of items turned off, as `actor`.
  """
  @callback import_context_switches(off :: [term()], tenant_id :: String.t(), actor :: term()) ::
              {:ok, %{off: non_neg_integer(), on: non_neg_integer()}}
              | {:error, String.t(), term()}

  @doc """
  `Assistant.ContextSwitch.Item.valid?/1` and `refusal/0`: whether a key
  from a file is an item a switch may have, and what one that is not is
  told, for the import's preview.
  """
  @callback context_switch_item?(item :: term()) :: boolean()
  @callback context_switch_refusal() :: String.t()

  @doc """
  `Assistant.MigrationGuides.list/1`: the tenant's own guide topics, for
  the settings export (format version 11).
  """
  @callback guide_topics(tenant_id :: String.t()) :: {:ok, [struct()]} | {:error, term()}

  @doc """
  `Assistant.MigrationGuides.import/3`: writes an import's guide topics,
  each `%{"slug" => _, "kind" => _, "title" => _, "source_platform" => _,
  "text" => _, "enabled" => _}`, as `actor`.
  """
  @callback import_guide_topics(topics :: [map()], tenant_id :: String.t(), actor :: term()) ::
              {:ok, non_neg_integer()} | {:error, String.t(), term()}

  @doc """
  `Assistant.PluginNotes.list/1`: the tenant's notes for the assistant per
  plugin, for the settings export (format version 12).
  """
  @callback plugin_notes(tenant_id :: String.t()) :: {:ok, [struct()]} | {:error, term()}

  @doc """
  `Assistant.PluginNotes.import/4`: writes an import's plugin notes, each
  `%{"plugin_id" => _, "text" => _}`, as `actor`, each held to the room
  its plugin's topic leaves here (`Mcp.PipelineGuide.note_room/2`).
  """
  @callback import_plugin_notes(notes :: [map()], tenant_id :: String.t(), actor :: term()) ::
              {:ok, non_neg_integer()} | {:error, String.t(), term()}

  @doc "See `c:plugin_notes/1`."
  def plugin_notes(tenant_id), do: impl().plugin_notes(tenant_id)

  @doc "See `c:import_plugin_notes/3`."
  def import_plugin_notes(notes, tenant_id, actor),
    do: impl().import_plugin_notes(notes, tenant_id, actor)

  @doc "See `c:guide_topics/1`."
  def guide_topics(tenant_id), do: impl().guide_topics(tenant_id)

  @doc "See `c:import_guide_topics/3`."
  def import_guide_topics(topics, tenant_id, actor),
    do: impl().import_guide_topics(topics, tenant_id, actor)

  @doc "See `c:import_recipe_create/3`."
  def import_recipe_create(attrs, tenant_id, actor),
    do: impl().import_recipe_create(attrs, tenant_id, actor)

  @doc "See `c:context_overrides/1`."
  def context_overrides(tenant_id), do: impl().context_overrides(tenant_id)

  @doc "See `c:import_context_overrides/3`."
  def import_context_overrides(overrides, tenant_id, actor),
    do: impl().import_context_overrides(overrides, tenant_id, actor)

  @doc "See `c:context_switches/1`."
  def context_switches(tenant_id), do: impl().context_switches(tenant_id)

  @doc "See `c:import_context_switches/3`."
  def import_context_switches(off, tenant_id, actor),
    do: impl().import_context_switches(off, tenant_id, actor)

  @doc "See `c:context_switch_item?/1`."
  def context_switch_item?(item), do: impl().context_switch_item?(item)

  @doc "See `c:context_switch_refusal/0`."
  def context_switch_refusal, do: impl().context_switch_refusal()

  @doc "See `c:import_recipe_replace/3`."
  def import_recipe_replace(recipe, attrs, actor),
    do: impl().import_recipe_replace(recipe, attrs, actor)

  defp impl, do: Application.fetch_env!(:alternera_proxy, :export_import_hooks)
end
