defmodule AlterneraProxy.Plugins.Camel.Editor do
  @moduledoc """
  Editor for a Camel step's settings (`AlterneraProxy.Plugins.Camel`): the
  plugin hosts' step editor (`AlterneraProxy.PluginHosts.StepEditor`, whose
  moduledoc lists its fields and assigns) in Camel's words, with the route
  as the operation.
  """
  use Phoenix.LiveComponent

  alias AlterneraProxy.PluginHosts.StepEditor
  alias AlterneraProxy.Plugins.Camel

  defp editor do
    %StepEditor{
      step: Camel.step(),
      intro:
        "Calls a Camel route on a plugin host the proxy runs, each input below a field of its body, a header or an exchange property, and keeps its answer. In the preview it sends nothing until you play it.",
      op_label: "Route",
      op_choose: "Choose a route...",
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
