defmodule AlterneraProxyWeb.PipelinesLive.Plugins.PivotEditor do
  @moduledoc """
  Editor for a pivot step (`AlterneraProxy.Pipelines.Constructs.Continue`,
  `AlterneraProxy.Pipelines.Constructs.Upstream`). A pivot has no settings: the editor
  says what it does. It stands in Implementation alone, added from
  Implementation's picker while that is empty: Before runs on the request
  ahead of it, After on the response that comes back. The pipeline
  editor's card for a pivot draws the upstream call in place of this
  editor (`PipelinesLive.Editor`); the plugin still names it as its
  editor.

  Assigns from the pipeline editor: `id`, `prefix`, `plugin` (the step's
  plugin id) and `read_only`; it ignores the others.
  """
  use AlterneraProxyWeb, :live_component

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:plugin, fn -> "continue" end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={"#{@prefix}-pivot"} class="text-sm text-gray-600 dark:text-gray-300 space-y-1">
      <p :if={@plugin == "upstream"}>
        Calls the site's upstream now, with the request as Before leaves it.
        Inner pipelines do not run.
      </p>
      <p :if={@plugin != "upstream"}>
        Runs the next matched pipeline, then the upstream (or the 404 on a site with no upstream).
      </p>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        Before runs on the request; After runs on the response that comes back.
      </p>
    </div>
    """
  end
end
