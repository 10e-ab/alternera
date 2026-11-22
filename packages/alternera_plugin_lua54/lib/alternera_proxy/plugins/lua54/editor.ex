defmodule AlterneraProxy.Plugins.Lua54.Editor do
  @moduledoc """
  The Lua 5.4 step's editor: the framework's
  `PluginWasmFramework.StepEditor` over `Lua54.language/0`, and the Help it
  shows. The colouring is registered by `Lua54.EditorMode`.
  """

  use Phoenix.LiveComponent

  alias AlterneraProxy.Plugins.Lua54
  alias AlterneraProxy.PluginWasmFramework.StepEditor

  @impl true
  def update(assigns, socket), do: StepEditor.update(Lua54.language(), assigns, socket)

  @impl true
  def handle_event(event, params, socket),
    do: StepEditor.handle_event(Lua54.language(), event, params, socket)

  @impl true
  def handle_async(name, result, socket),
    do: StepEditor.handle_async(Lua54.language(), name, result, socket)

  @impl true
  def render(assigns), do: StepEditor.render(Lua54.language(), assigns)

  @doc "What the Help disclosure shows, given `direction` and `prefix`."
  def help(assigns) do
    ~H"""
    <div id={"#{@prefix}-help"} class="space-y-2 text-xs text-gray-600 dark:text-gray-300">
      <p>
        The script is a Lua 5.4 chunk: <code>return</code>
        gives the result, and returning nothing leaves the target as it was.
        Return a string for a body, a header or a query parameter
        (<code>json.encode(value)</code>
        for JSON, which also sets a JSON content type), with an optional second value for the content type. A variable takes any value JSON can hold.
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
        for the To rows, <code>json</code>, <code>obj</code>, <code>arr</code>, <code>map</code>, <code>merge</code>, <code>blank</code>, <code>omit_blank</code>, <code>store.get/put/update/delete/list</code>, <code>tenant.var</code>, <code>tenant.secret</code>, <code>pipeline.call(name, inputs)</code>, <code>fail(type, message, status)</code>, <code>now</code>, <code>uuid</code>, <code>time.add</code>,
        <code>random</code>
        and <code>log(…)</code>. Not yet here: <code>xml</code>, <code>os</code>,
        <code>random.seed</code>
        and the options of <code>json.encode</code>.
      </p>
    </div>
    """
  end
end
