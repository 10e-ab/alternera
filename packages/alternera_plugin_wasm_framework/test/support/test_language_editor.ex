defmodule AlterneraProxy.PluginWasmFramework.TestLanguage.Editor do
  @moduledoc """
  The test language's step editor: the framework's
  `PluginWasmFramework.StepEditor` over `TestLanguage.language/0`, the
  thin LiveComponent a language plugin writes.
  """
  use Phoenix.LiveComponent

  alias AlterneraProxy.PluginWasmFramework.StepEditor
  alias AlterneraProxy.PluginWasmFramework.TestLanguage

  @impl true
  def update(assigns, socket), do: StepEditor.update(TestLanguage.language(), assigns, socket)

  @impl true
  def handle_event(event, params, socket),
    do: StepEditor.handle_event(TestLanguage.language(), event, params, socket)

  @impl true
  def handle_async(name, result, socket),
    do: StepEditor.handle_async(TestLanguage.language(), name, result, socket)

  @impl true
  def render(assigns), do: StepEditor.render(TestLanguage.language(), assigns)

  @doc "What the Help disclosure shows."
  def help(assigns) do
    ~H"""
    <p id={"#{@prefix}-help"} class="text-xs text-gray-500 dark:text-gray-300">
      The source picks one fixed behaviour of the test guest, on the {@direction}.
    </p>
    """
  end
end
