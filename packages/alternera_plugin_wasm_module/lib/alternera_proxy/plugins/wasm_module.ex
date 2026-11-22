defmodule AlterneraProxy.Plugins.WasmModule do
  @moduledoc """
  The WebAssembly module step: runs a compiled module the user uploads
  into the step itself, on the request or the response, in a fresh
  WebAssembly instance per call. What it returns goes where its To rows
  say, as a language step's returned value does.

  The module belongs to the step, as a script belongs to a Script step:
  it is stored once per tenant by digest (`Plugin.Provisional.Files`)
  and the step's settings pin the digest, so a pipeline revision pins
  one exact module and the revision history is the module's history.
  There is no catalogue of modules apart from the steps.

  Everything else is the WebAssembly framework's
  (`PluginWasmFramework.Language` with `step_module?: true`): the
  settings, the run, the configuration text handed to the module as its
  source and checked on save by its `alternera_check`, the named
  parameters it declares and the step binds (`PluginWasmFramework.Uses`),
  the upload and its checks (`PluginWasmFramework.Upload`) and the editor
  (`PluginWasmFramework.StepEditor`). This module names the plugin and
  reads its guards from the node's config (`upload_settings/0`).

  Experimental: installed only with `:experimental_plugins` set
  (`Pipelines.PluginRegistry`) until the runtime binding is chosen.
  """

  use AlterneraProxy.Plugin,
    id: "wasm_module",
    docs: "../../../docs/wasm_module.md",
    guide: "../../../docs/guide.md",
    directional: true,
    stoppable: true,
    run_in_task: true,
    body_handles: true,
    name: "WebAssembly module",
    description:
      "Runs a compiled WebAssembly (WASM) module uploaded into the step on the body and sends on what it returns: for a transform written in a compiled language. The step's configuration text is handed to the module, and the stores, pipelines, variables and secrets the module declares are bound to the tenant's own in the step.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing
  @behaviour AlterneraProxy.Plugin.Provisional.Files

  alias AlterneraProxy.Plugins.WasmModule.Editor
  alias AlterneraProxy.PluginWasmFramework.Language
  alias AlterneraProxy.PluginWasmFramework.Upload

  @app :alternera_plugin_wasm_module
  @defaults %{
    uploads_enabled: true,
    max_module_bytes: 8 * 1_048_576,
    uploads_per_minute: 10,
    max_tenant_bytes: 256 * 1_048_576
  }

  @doc "The language the framework runs this step as."
  @spec language() :: Language.t()
  def language do
    %Language{
      plugin: __MODULE__,
      name: "WebAssembly module",
      step_module?: true,
      editor_mode: "wasm_module_config",
      starter: %{request: "", response: ""},
      editor: Editor,
      help: &Editor.help/1
    }
  end

  @doc """
  The node's guards on uploads, from the application env of
  `:alternera_plugin_wasm_module` (`config/runtime.exs` sets them from
  the environment): `uploads_enabled` (true), `max_module_bytes` (8 MiB),
  `uploads_per_minute` (10 new modules a tenant compiles a minute on
  this node) and `max_tenant_bytes` (256 MiB of a tenant's stored
  modules).
  """
  @spec upload_settings() :: AlterneraProxy.PluginWasmFramework.Upload.settings()
  def upload_settings do
    get = fn key -> Application.get_env(@app, key, Map.fetch!(@defaults, key)) end

    %{
      enabled?: get.(:uploads_enabled) != false,
      max_bytes: get.(:max_module_bytes),
      per_minute: get.(:uploads_per_minute),
      max_tenant_bytes: get.(:max_tenant_bytes)
    }
  end

  @impl true
  def outputs, do: Language.outputs()

  @impl true
  def init(settings), do: Language.init(language(), settings)

  @impl true
  def load(settings), do: Language.load_step(language(), settings)

  @impl true
  def signature(settings, derived), do: Language.signature(language(), settings, derived)

  @impl true
  def call(inputs, opts, context), do: Language.call(language(), inputs, opts, context)

  @impl true
  def editor, do: Editor

  @impl true
  def describe(settings), do: Language.describe(language(), settings)

  @impl true
  def settings_schema, do: Language.settings_schema(language())

  @impl true
  def raises(settings), do: Language.raises(language(), settings)

  @impl AlterneraProxy.Plugin.Provisional.Files
  def pinned_files(settings), do: Language.pinned_files(settings)

  @impl AlterneraProxy.Plugin.Provisional.Files
  def check_file(bytes), do: Upload.check_file(language(), bytes)

  @impl AlterneraProxy.Plugin.Provisional.Files
  def accept_file(tenant_id, user_id, name, bytes),
    do: Upload.accept(language(), tenant_id, user_id, name, bytes)

  @impl AlterneraProxy.Plugin.Provisional.Files
  def file_extension, do: "wasm"

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def produces_response?(settings), do: Language.produces_response?(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def pipelines_called(settings), do: Language.bound_pipelines(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def stores(settings), do: Language.bound_stores(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def rename(settings, kind, old, new), do: Language.rename_bound(settings, kind, old, new)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def tenant_vars_unseen?(_settings), do: false

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def own_heap?, do: true

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def initial_settings(side), do: Language.initial_settings(language(), side)

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true
end
