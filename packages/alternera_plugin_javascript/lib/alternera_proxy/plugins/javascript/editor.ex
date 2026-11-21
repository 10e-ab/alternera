defmodule AlterneraProxy.Plugins.Javascript.Editor do
  @moduledoc """
  The JavaScript step's editor: the framework's
  `PluginWasmFramework.StepEditor` over `Javascript.language/0`, and the
  Help it shows. The colouring is registered by `Javascript.EditorMode`.
  """

  use Phoenix.LiveComponent

  alias AlterneraProxy.Plugins.Javascript
  alias AlterneraProxy.PluginWasmFramework.StepEditor

  @impl true
  def update(assigns, socket), do: StepEditor.update(Javascript.language(), assigns, socket)

  @impl true
  def handle_event(event, params, socket),
    do: StepEditor.handle_event(Javascript.language(), event, params, socket)

  @impl true
  def handle_async(name, result, socket),
    do: StepEditor.handle_async(Javascript.language(), name, result, socket)

  @impl true
  def render(assigns), do: StepEditor.render(Javascript.language(), assigns)

  @doc "What the Help disclosure shows, given `direction` and `prefix`."
  def help(assigns) do
    ~H"""
    <div id={"#{@prefix}-help"} class="space-y-2 text-xs text-gray-600 dark:text-gray-300">
      <p>
        The script is the body of a function: <code>return</code>
        gives the result, and returning nothing leaves the target as it was.
        Return a string for a body, a header or a query parameter
        (<code>JSON.stringify(value)</code>
        for JSON), or <code>{"{ body, contentType }"}</code>
        to set the body's content type too. A variable takes any JSON value.
      </p>
      <p :if={@direction == "response"}>
        It reads <code>res</code>
        (<code>res.body</code>, <code>res.headers</code>, <code>res.status</code>) and the request as it was forwarded, <code>req</code>, without its body.
      </p>
      <p :if={@direction != "response"}>
        It reads <code>req</code>: <code>req.body</code>, <code>req.headers</code>, <code>req.query</code>, <code>req.path</code>, <code>req.method</code>, <code>req.path_params</code>.
      </p>
      <p>
        Also <code>vars</code>, <code>steps</code>, <code>input</code>, <code>context</code>,
        <code>err</code>
        in a catch, <code>outputs.name = value</code>
        for the To rows, <code>store.get/put/update/delete/list</code>, <code>tenant.var</code>, <code>tenant.secret</code>, <code>pipeline.call(name, inputs)</code>,
        <code>fail(type, message, status)</code>
        and <code>log(…)</code>. Everything is synchronous: no <code>import</code>, <code>await</code>
        or timers.
      </p>
    </div>
    """
  end
end
