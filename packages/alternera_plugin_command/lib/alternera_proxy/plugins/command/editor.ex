defmodule AlterneraProxy.Plugins.Command.Editor do
  @moduledoc """
  Editor for a Command step's settings (`AlterneraProxy.Plugins.Command`):
  the plugin hosts' step editor (`AlterneraProxy.PluginHosts.StepEditor`,
  whose moduledoc lists its fields and assigns).
  """
  use Phoenix.LiveComponent

  alias AlterneraProxy.PluginHosts.StepEditor
  alias AlterneraProxy.Plugins.Command

  defp editor do
    %StepEditor{
      step: Command.step(),
      intro:
        "Calls an operation of a command plugin host the proxy runs, with the inputs below as one JSON object, and keeps its JSON answer. In the preview it sends nothing until you play it.",
      op_label: "Operation",
      op_choose: "Choose an operation...",
      op_placeholder: "customer.lookup"
    }
  end

  @impl true
  def update(assigns, socket), do: StepEditor.update(editor(), assigns, socket)

  @impl true
  def handle_event(event, params, socket),
    do: StepEditor.handle_event(editor(), event, params, socket)

  @impl true
  def handle_async(name, result, socket),
    do: StepEditor.handle_async(editor(), name, result, socket)

  @impl true
  def render(assigns), do: StepEditor.render(editor(), assigns)
end
