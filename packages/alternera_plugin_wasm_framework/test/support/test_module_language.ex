defmodule AlterneraProxy.PluginWasmFramework.TestModuleLanguage do
  @moduledoc """
  A step-module language for the package's own tests: the shape of the
  WebAssembly module step (`step_module?: true`, a module uploaded into
  the step), with upload guards of its own.
  """

  use AlterneraProxy.Plugin,
    id: "wasm_framework_test_module",
    directional: true,
    stoppable: true,
    run_in_task: true,
    body_handles: true,
    name: "Test module",
    description: "A step running a module uploaded into it, for the framework's tests.",
    feature: nil

  alias AlterneraProxy.PluginWasmFramework.Language

  @doc "The language this plugin runs."
  def language do
    %Language{
      plugin: __MODULE__,
      name: "Test module",
      step_module?: true,
      editor_mode: "plain",
      starter: %{request: "", response: ""},
      editor: AlterneraProxy.PluginWasmFramework.TestModuleLanguage.Editor
    }
  end

  @doc "The guards on uploads."
  def upload_settings,
    do: %{enabled?: true, max_bytes: 1_048_576, per_minute: 10, max_tenant_bytes: 8_388_608}

  @impl true
  def outputs, do: Language.outputs()

  @impl true
  def init(settings), do: Language.init(language(), settings)

  @impl true
  def load(settings), do: Language.load_step(language(), settings)

  @impl true
  def call(inputs, opts, context), do: Language.call(language(), inputs, opts, context)

  @impl true
  def editor, do: language().editor

  @impl true
  def describe(settings), do: Language.describe(language(), settings)
end
