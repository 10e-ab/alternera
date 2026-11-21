defmodule AlterneraProxy.Plugins.WasmModule.Editor do
  @moduledoc """
  The WebAssembly module step's editor: the framework's
  `PluginWasmFramework.StepEditor` over `WasmModule.language/0`, which
  draws the upload, the module's card and its bindings for a step-module
  language, and the Help it shows. The configuration's colouring is
  registered by `WasmModule.EditorMode`.
  """

  use Phoenix.LiveComponent

  alias AlterneraProxy.Plugins.WasmModule
  alias AlterneraProxy.PluginWasmFramework.StepEditor

  @impl true
  def mount(socket), do: {:ok, StepEditor.mount(WasmModule.language(), socket)}

  @impl true
  def update(assigns, socket), do: StepEditor.update(WasmModule.language(), assigns, socket)

  @impl true
  def handle_event(event, params, socket),
    do: StepEditor.handle_event(WasmModule.language(), event, params, socket)

  @impl true
  def handle_async(name, result, socket),
    do: StepEditor.handle_async(WasmModule.language(), name, result, socket)

  @impl true
  def render(assigns), do: StepEditor.render(WasmModule.language(), assigns)

  @doc "What the Help disclosure shows, given `direction` and `prefix`."
  def help(assigns) do
    ~H"""
    <div id={"#{@prefix}-help"} class="space-y-2 text-xs text-gray-600 dark:text-gray-300">
      <p>
        Upload a compiled WebAssembly module built on the guest interface: the Rust crate or the C header in the WebAssembly framework. It runs once per message in a fresh instance, within the step's time and memory limits.
      </p>
      <p>
        The configuration text is handed to the module as it is; the module checks it when the pipeline is saved and refuses it with a line number.
      </p>
      <p>
        The stores, pipelines, tenant variables and secrets the module declares appear under the card: bind each to one of this tenant's. The module reaches those and nothing else.
      </p>
    </div>
    """
  end
end
