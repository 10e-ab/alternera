defmodule AlterneraProxy.PluginWasmFramework.TestLanguage do
  @moduledoc """
  A language plugin over the package's test guest (`test/guest/test_guest.c`,
  built into `test/fixtures/test_guest.wasm`), for the package's own tests
  and the kit's: the shape a real language plugin has, with a guest whose
  "source" picks one fixed behaviour instead of being a program.
  """

  use AlterneraProxy.Plugin,
    id: "wasm_framework_test_language",
    directional: true,
    stoppable: true,
    run_in_task: true,
    body_handles: true,
    name: "Test language",
    description: "A language step over the framework's test guest, for its tests.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  alias AlterneraProxy.PluginWasmFramework.Language

  @language %Language{
    plugin: __MODULE__,
    name: "Test language",
    module_path: Path.expand("../fixtures/test_guest.wasm", __DIR__),
    editor_mode: "plain",
    starter: %{request: "body request", response: "body response"},
    editor: AlterneraProxy.PluginWasmFramework.TestLanguage.Editor,
    help: &AlterneraProxy.PluginWasmFramework.TestLanguage.Editor.help/1,
    format_worker: "/assets/js/js_format_worker.js"
  }

  @doc "The language this plugin runs."
  def language, do: @language

  @impl true
  def outputs, do: Language.outputs()

  @impl true
  def init(settings), do: Language.init(@language, settings)

  @impl true
  def load(settings), do: Language.load_step(@language, settings)

  @impl true
  def signature(settings, derived), do: Language.signature(settings, derived)

  @impl true
  def call(inputs, opts, context), do: Language.call(@language, inputs, opts, context)

  @impl true
  def editor, do: @language.editor

  @impl true
  def describe(settings), do: Language.describe(@language, settings)

  @impl true
  def settings_schema, do: Language.settings_schema(@language)

  @impl true
  def raises(settings), do: Language.raises(@language, settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def produces_response?(settings), do: Language.produces_response?(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def pipelines_called(settings), do: Language.pipelines_called(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def tenant_vars_unseen?(settings), do: Language.tenant_vars_unseen?(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def own_heap?, do: true

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def initial_settings(side), do: Language.initial_settings(@language, side)

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true
end
