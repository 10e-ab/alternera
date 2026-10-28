defmodule AlterneraProxyWeb.PipelinesLive.FlowStepEditor do
  @moduledoc """
  The configuration of the step picked in a flow view
  (`PipelinesLive.FlowComponents`): the plugin's own step editor, the one
  the pipeline editor shows (`Editor.StepBodies.step_editor/1`), locked
  until the details' **Edit inline** (`FlowComponents`, which sends `edit`
  here), and then **Save** and **Cancel**.

  The step editor reports each change to this component
  (`Editor.notify_step_settings_changed/2` names it as `notify`), which
  keeps the settings as typed until Save. Save goes through
  `FlowState.save_step/4`: into the draft when the user has the pipeline
  open in an editor (the editor shows it as their own unsaved edit, and
  saving stays the editor's), else to the pipeline, refused when it
  changed since the flow read it. On success the flow reads itself again:
  the page gets `:flow_step_saved`, a component owner (`notify`, the
  Workbench's flow tab) `send_update/2` with `flow_step_saved: true`.

  Cancel drops what was typed: the step editor is drawn again under a new
  id, from the settings the flow holds. A Script editor's "Generate from
  step input" needs a preview exchange the flow has none of; it is told
  so (`generate_note`).
  """

  use AlterneraProxyWeb, :live_component

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Plugins
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepBodies
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.NameHints

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       editing?: false,
       typed: nil,
       base: nil,
       generation: 0,
       message: nil,
       saving?: false,
       step: nil,
       drawn: nil,
       call_targets: nil,
       proxy_users: nil
     )}
  end

  # The step editor's change, kept until Save.
  @impl true
  def update(%{step_settings_changed: {_key, settings}}, socket) do
    if socket.assigns.editing?,
      do: {:ok, assign(socket, :typed, settings)},
      else: {:ok, socket}
  end

  def update(%{step_input_requested: {_key, step_editor, _mode}}, socket) do
    send_update(step_editor, %{
      generate_note: "The flow has no exchange to build from. Use Edit in the pipeline editor."
    })

    {:ok, socket}
  end

  # Another step picked, or another step now where it was (a step put in
  # before it in the draft): whatever was being typed for the last one
  # goes. A Call step's editor names its pipeline from the list it is
  # given, so the list is read before it is drawn, locked or not.
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    step = step_of(assigns.node)

    socket =
      cond do
        socket.assigns.step != step ->
          reset(socket, step, nil)

        # Locked, it shows the step's settings as the flow has them now
        # (the draft changed them): drawn again from those.
        not socket.assigns.editing? and socket.assigns.drawn != assigns.node.settings ->
          assign(socket, generation: socket.assigns.generation + 1)

        true ->
          socket
      end

    socket = assign(socket, :drawn, assigns.node.settings)

    {:ok, load_editor_context(socket)}
  end

  defp reset(socket, step, message) do
    assign(socket,
      step: step,
      editing?: false,
      typed: nil,
      saving?: false,
      message: message,
      generation: socket.assigns.generation + 1
    )
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :editor, editor(assigns.node))

    ~H"""
    <section id={@id}>
      <div class="mb-1.5 flex items-center gap-2">
        <h3 class="ap-flow-details-heading mb-0 flex-1">Configuration</h3>
        <%= if @editing? and @editor != nil and @can_write? do %>
          <button
            type="button"
            id={"#{@id}-cancel"}
            phx-click="cancel"
            phx-target={@myself}
            class="ap-btn ap-btn-secondary ap-btn-xs"
          >
            Cancel
          </button>
          <button
            type="button"
            id={"#{@id}-save"}
            phx-click="save"
            phx-target={@myself}
            disabled={@saving?}
            class="ap-btn ap-btn-primary ap-btn-xs"
          >
            {save_label(@flow, @node)}
          </button>
        <% end %>
      </div>

      <.callout :if={@message} id={"#{@id}-message"} kind={elem(@message, 0)} size={:sm} class="mb-2">
        {elem(@message, 1)}
      </.callout>

      <%= case @editor do %>
        <% nil -> %>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            {no_editor_text(@node)}
          </p>
        <% module -> %>
          <%!-- Locked as the read-only pipeline editor is: one disabled
               fieldset around every field and button; the code editor
               reads `read_only` itself. --%>
          <fieldset
            data-locked={to_string(not @editing?)}
            disabled={not @editing?}
            class="min-w-0 border-0 p-0 m-0"
          >
            <.live_component
              module={module}
              id={"#{@id}-plugin-#{@generation}"}
              prefix={"#{@id}-#{@generation}"}
              node_key={@node.path}
              plugin={@node.plugin}
              section={@node.side}
              settings={Draft.editor_settings(@node.plugin, @node.settings, @node.side)}
              errors={[]}
              tenant_id={@flow.tenant_id}
              read_only={not @editing?}
              json_paths={%{request: [], response: []}}
              name_hints={NameHints.none()}
              played_header_names={[]}
              step_input?={false}
              input_as_recorded?={false}
              starter={nil}
              pipelines={@call_targets || []}
              pipeline_id={@node.pipeline_id}
              calls_back={MapSet.new()}
              granted_proxy_users={@proxy_users || []}
              editing_in={%{node: nil, clients: []}}
              steps_before={[]}
              cache_ids={[]}
              notify={@myself}
            />
          </fieldset>
      <% end %>
    </section>
    """
  end

  defp save_label(%{draft: %{}, pipeline: pipeline}, node) do
    if node.pipeline_id == to_string(pipeline.id), do: "Put in draft", else: "Save"
  end

  defp save_label(_flow, _node), do: "Save"

  @doc """
  Whether `node` (a flow step) has a step editor to show and unlock: an
  installed, licensed plugin with settings. The details' Edit inline
  (`FlowComponents`) is offered for those, and sends `edit` here.
  """
  @spec editable?(map()) :: boolean()
  def editable?(node), do: editor(node) != nil

  # The step editor of a plugin step whose plugin is installed and
  # licensed, and has settings to edit; nil for the rest.
  defp editor(%{kind: :step, plugin: plugin_id}) when is_binary(plugin_id) do
    with {:ok, plugin} <- Plugins.fetch(plugin_id),
         true <- Plugins.licensed?(plugin),
         false <- plugin in [Plugins.Continue, Plugins.Upstream] do
      StepBodies.step_editor(plugin)
    else
      _none -> nil
    end
  end

  defp editor(_node), do: nil

  defp no_editor_text(%{plugin: plugin}) when plugin in ["continue", "upstream"],
    do: "No settings: it passes the request on."

  defp no_editor_text(%{note: "not installed"}), do: "The plugin is not installed."
  defp no_editor_text(%{note: "not licensed"}), do: "The plugin is not licensed here."
  defp no_editor_text(_node), do: "No settings."

  @impl true
  # Edit inline pressed again while editing: what was typed stays.
  def handle_event("edit", _params, %{assigns: %{editing?: true}} = socket),
    do: {:noreply, socket}

  # The lists the editor offers (a Call step's pipelines, a Request step's
  # proxy users) are read again: pipelines may have come or gone since the
  # step was drawn.
  def handle_event("edit", _params, %{assigns: %{can_write?: true}} = socket) do
    {:noreply,
     socket
     |> assign(call_targets: nil, proxy_users: nil)
     |> load_editor_context()
     |> assign(editing?: true, typed: nil, message: nil, base: socket.assigns.node.settings)}
  end

  def handle_event("edit", _params, socket) do
    Logger.warning(
      "PipelinesLive.FlowStepEditor: edit of step #{socket.assigns.node.path} refused: " <>
        "the user may not write pipelines"
    )

    {:noreply, assign(socket, :message, {:error, "You may not edit pipelines in this tenant."})}
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, reset(socket, socket.assigns.step, nil)}
  end

  def handle_event("save", _params, %{assigns: %{can_write?: false}} = socket) do
    Logger.warning(
      "PipelinesLive.FlowStepEditor: save of step #{socket.assigns.node.path} refused: " <>
        "the user may not write pipelines"
    )

    {:noreply, assign(socket, :message, {:error, "You may not edit pipelines in this tenant."})}
  end

  def handle_event("save", _params, %{assigns: %{typed: nil}} = socket) do
    {:noreply, reset(socket, socket.assigns.step, {:info, "Nothing changed."})}
  end

  # The flow redraws when the pipeline is saved anywhere: a step whose
  # settings moved under the edit is not overwritten with what was typed
  # over the old ones.
  def handle_event("save", _params, %{assigns: %{node: %{settings: now}, base: base}} = socket)
      when now != base do
    Logger.info(
      "PipelinesLive.FlowStepEditor: step #{socket.assigns.node.path} changed while edited; not saved"
    )

    {:noreply,
     assign(socket,
       message:
         {:warning,
          "Someone changed this step while you edited it. Cancel to see their version, then edit again."}
     )}
  end

  def handle_event("save", _params, socket) do
    %{flow: flow, node: node, typed: typed, current_user: user} = socket.assigns
    socket = assign(socket, :saving?, true)

    case FlowState.save_step(flow, node, typed, user) do
      {:ok, how} ->
        # Put in the draft, the flow redraws from the draft's own change
        # (`{:editing_observed, key}`); a save reads it again.
        if how == :saved, do: notify_saved(socket.assigns.notify)

        message =
          case how do
            :draft -> {:success, "Put in your draft. Save the pipeline in the editor."}
            :saved -> {:success, "Saved."}
          end

        {:noreply, reset(socket, step_of(node), message)}

      {:error, :changed} ->
        {:noreply,
         assign(socket,
           saving?: false,
           message:
             {:warning,
              "The pipeline changed since this flow read it. Cancel, then open the flow again."}
         )}

      {:error, message} ->
        {:noreply, assign(socket, saving?: false, message: {:error, message})}
    end
  end

  # The step the editor is open on: its place, and which step is there.
  defp step_of(node), do: {node.path, node.step_id, node.plugin}

  defp notify_saved(nil), do: send(self(), :flow_step_saved)
  defp notify_saved(target), do: send_update(target, %{flow_step_saved: true})

  # What a Call step's and a Request step's editors list, read once, when
  # an edit starts.
  defp load_editor_context(socket) do
    case socket.assigns.node.plugin do
      "call" when is_nil(socket.assigns.call_targets) ->
        assign(socket, :call_targets, call_targets(socket.assigns))

      "request" when is_nil(socket.assigns.proxy_users) ->
        assign(socket, :proxy_users, ProxyUser.granted_proxy_users(socket.assigns.flow.tenant_id))

      _other ->
        socket
    end
  end

  defp call_targets(%{flow: flow, current_user: user, node: node}) do
    Pipeline
    |> Ash.Query.filter(id != ^node.pipeline_id)
    |> Ash.Query.select([:id, :name, :parameters, :context] ++ Flow.keys())
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: flow.tenant_id)
    |> case do
      {:ok, pipelines} ->
        Enum.map(pipelines, &Editor.call_target/1)

      {:error, error} ->
        Logger.error(
          "PipelinesLive.FlowStepEditor: the pipelines a Call step may run were not read: " <>
            inspect(error)
        )

        []
    end
  end
end
