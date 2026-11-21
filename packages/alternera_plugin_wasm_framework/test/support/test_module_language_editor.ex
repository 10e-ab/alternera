defmodule AlterneraProxy.PluginWasmFramework.TestModuleLanguage.Editor do
  @moduledoc """
  The test step-module language's editor: the framework's
  `PluginWasmFramework.StepEditor` over `TestModuleLanguage.language/0`,
  with the upload `mount/1` allows.
  """
  use Phoenix.LiveComponent

  alias AlterneraProxy.PluginWasmFramework.StepEditor
  alias AlterneraProxy.PluginWasmFramework.TestModuleLanguage

  @impl true
  def mount(socket), do: {:ok, StepEditor.mount(TestModuleLanguage.language(), socket)}

  @impl true
  def update(assigns, socket),
    do: StepEditor.update(TestModuleLanguage.language(), assigns, socket)

  @impl true
  def handle_event(event, params, socket),
    do: StepEditor.handle_event(TestModuleLanguage.language(), event, params, socket)

  @impl true
  def handle_async(name, result, socket),
    do: StepEditor.handle_async(TestModuleLanguage.language(), name, result, socket)

  @impl true
  def render(assigns), do: StepEditor.render(TestModuleLanguage.language(), assigns)
end
