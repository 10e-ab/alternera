defmodule AlterneraWeb.PipelinesLive.FlowStepEditor do
  @moduledoc """
  The configuration of the step picked in a flow view
  (`PipelinesLive.FlowComponents`): the plugin's own step editor, the one
  the pipeline editor shows (`Editor.StepBodies.step_editor/1`). It is
  locked, as the read-only pipeline editor is, except in the flow's edit
  mode (`FlowEditing`) on a step of the flow's own pipeline: there every
  change the step editor reports (`Editor.notify_step_settings_changed/2`
  names this component as `notify`) goes into the draft at once as a
  `set_settings` operation (`FlowState.save_step/4`), as the pipeline's
  own fields do, and the flow draws the draft again. A wrapper's or a
  called pipeline's step stays locked: it is changed in its own flow.

  While it is unlocked the step editor is not drawn again from the draft
  on its own changes, only when another step is picked or edit mode ends.
  The flow draws a change a moment after it (`FlowState.schedule_follow/1`)
  and draws its details in between for its own reasons (a dry run's result
  arriving), so its copy of the step can be older than what the editor
  holds: the step editor gets the settings it last reported (`latest`)
  instead, and those it reported and the flow has not drawn yet (`unseen`)
  tell its own change coming back from someone else's. Someone else's
  change is drawn, over what is being typed.

  A For each's **Make it a pipeline** arrives here too
  (`make_loop_pipeline`, `FlowState.make_loop_pipeline/4`).

  A Script editor's "Generate from step input" builds its starter
  (`Plugins.Script.Starter`) from the body the step gets in the flow's dry
  run (`FlowState.step_input/2`), saves it as any change, and hands the
  Script editor the new settings; without one it says why
  (`generate_note`). A Script step just added (`FlowState`'s
  `starter_due`) gets the same, once, when the dry run first reaches it
  and its source is still the default one.
  """

  use AlterneraWeb, :live_component

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Pipelines.ApiDefinitions.StepSettings
  alias Alternera.Pipelines.ConfiguredBy
  alias Alternera.Pipelines.Constructs
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SharedNames
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.StepEditing
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.StoreRefs
  alias Alternera.Plugin.Editor.LocationPicker
  alias AlterneraWeb.PipelinesLive.ConfiguredByList
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.Editor.Draft
  alias AlterneraWeb.PipelinesLive.Editor.StepBodies
  alias AlterneraWeb.PipelinesLive.Editor.StepFields
  alias AlterneraWeb.PipelinesLive.ExchangePairs
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.NameHints
  alias AlterneraWeb.PipelinesLive.OtherPipelines

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       editing?: false,
       generation: 0,
       message: nil,
       step: nil,
       drawn: nil,
       call_targets: nil,
       clients: nil,
       store_names: nil,
       api_definitions: nil,
       shared_names: nil,
       configured_by: nil,
       latest: nil,
       unseen: [],
       auto_generated: nil,
       steps_before: [],
       name_hints: NameHints.none(),
       steps_before_of: nil
     )}
  end

  # The step editor's change: into the draft, in edit mode.
  @impl true
  def update(%{step_settings_changed: {_key, settings}}, %{assigns: %{editing?: true}} = socket) do
    %{flow: flow, node: node, current_user: user} = socket.assigns

    case FlowState.save_step(flow, node, settings, user) do
      {:ok, _how} ->
        {:ok, socket |> assign(:message, nil) |> reported(settings)}

      {:error, :changed} ->
        {:ok,
         socket
         |> assign(:latest, settings)
         |> assign(
           :message,
           {:warning, "The pipeline changed meanwhile: pick the step again."}
         )}

      {:error, message} ->
        {:ok, socket |> assign(:latest, settings) |> assign(:message, {:error, message})}
    end
  end

  # Apply to steps… in a Configuration step's review of a changed step
  # default (`ConfigurationEditor.StepDefaultsReview`).
  def update(%{apply_step_defaults: changes}, %{assigns: %{editing?: true}} = socket) do
    case FlowState.apply_step_defaults(socket.assigns.flow, changes) do
      :ok -> {:ok, assign(socket, :message, nil)}
      {:error, message} -> {:ok, assign(socket, :message, {:error, message})}
    end
  end

  def update(%{apply_step_defaults: _changes}, socket) do
    Logger.warning(
      "PipelinesLive.FlowStepEditor: step defaults applied to #{socket.assigns.node.path} while locked, dropped"
    )

    {:ok, socket}
  end

  # Make it a pipeline (`LoopPipeline`), asked for by the For each's editor.
  def update(%{make_loop_pipeline: _key}, %{assigns: %{editing?: true}} = socket) do
    %{flow: flow, node: node, current_user: user} = socket.assigns

    case FlowState.make_loop_pipeline(flow, node, current_settings(socket), user) do
      {:ok, pipeline} ->
        {:ok,
         socket
         |> assign(:call_targets, nil)
         |> reset(
           socket.assigns.step,
           {:info, "The steps are now the pipeline #{pipeline.name}."}
         )}

      {:error, message} ->
        {:ok, assign(socket, :message, {:error, message})}
    end
  end

  def update(%{make_loop_pipeline: _key}, socket) do
    Logger.warning(
      "PipelinesLive.FlowStepEditor: Make it a pipeline on #{socket.assigns.node.path} " <>
        "while locked, dropped"
    )

    {:ok, socket}
  end

  def update(%{step_settings_changed: _change}, socket) do
    Logger.warning(
      "PipelinesLive.FlowStepEditor: a change to #{socket.assigns.node.path} while locked, dropped"
    )

    {:ok, socket}
  end

  def update(
        %{step_input_requested: {_key, step_editor, mode, source}},
        %{assigns: %{editing?: true}} = socket
      ) do
    case generate(socket, mode, source) do
      {:ok, socket, settings} ->
        send_update(step_editor, %{settings: settings, generate_note: nil})
        {:ok, socket}

      {:error, socket, why} ->
        send_update(step_editor, %{generate_note: "No body before this step: #{why}."})
        {:ok, socket}
    end
  end

  def update(%{step_input_requested: {_key, step_editor, _mode, _source}}, socket) do
    send_update(step_editor, %{generate_note: "Change the script on Configuration."})
    {:ok, socket}
  end

  # Another pipeline of the tenant saved or deleted, handed on by the flow's
  # host (`OtherPipelines`): what the editor read from the other pipelines
  # (a Call step's pipelines, the shared names, the Configuration steps
  # that set the plugin's settings) is read again a moment later.
  # A component is drawn with its node before any of these can reach it;
  # one without a node yet has nothing to read again.
  def update(%{other_pipelines_changed: ids}, %{assigns: %{node: node}} = socket),
    do: {:ok, OtherPipelines.note(socket, ids, Map.get(node, :pipeline_id))}

  def update(%{refresh_other_pipelines: true}, %{assigns: %{node: _node}} = socket) do
    {:ok,
     socket
     |> OtherPipelines.refreshed()
     |> assign(call_targets: nil, shared_names: nil, configured_by: nil)
     |> load_editor_context()}
  end

  def update(%{other_pipelines_changed: _ids}, socket), do: {:ok, socket}

  def update(%{refresh_other_pipelines: true}, socket),
    do: {:ok, OtherPipelines.refreshed(socket)}

  # Another step picked, or another step now where it was (a step put in
  # before it in the draft): whatever was being typed for the last one
  # goes. A Call step's editor names its pipeline from the list it is
  # given, so the list is read before it is drawn, locked or not.
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    step = step_of(assigns.node)
    editing? = editing?(socket.assigns)

    socket =
      cond do
        # Unlocked anew, the lists the editor offers (a Call step's
        # pipelines, a Request step's clients) are read again: they
        # may have changed since the step was drawn.
        socket.assigns.editing? != editing? ->
          socket
          |> reset(step, nil)
          |> assign(
            editing?: editing?,
            call_targets: nil,
            clients: nil,
            store_names: nil,
            api_definitions: nil,
            shared_names: nil,
            configured_by: nil
          )

        socket.assigns.step != step ->
          reset(socket, step, nil)

        # Locked, it shows the step's settings as the flow has them now
        # (the draft changed them): drawn again from those.
        not socket.assigns.editing? and socket.assigns.drawn != assigns.node.settings ->
          assign(socket, generation: socket.assigns.generation + 1)

        socket.assigns.drawn != assigns.node.settings ->
          draft_moved(socket, assigns.node)

        true ->
          socket
      end

    socket = socket |> assign(:drawn, assigns.node.settings) |> assign_steps_before()

    {:ok, socket |> load_editor_context() |> generate_due()}
  end

  # The plugin's starter of `source` (the step's input in the dry run, or
  # the exchange's request or response body as recorded) in its settings,
  # saved into the draft: `{:ok, socket, settings}` (the editor form), or
  # `{:error, socket, why}`.
  defp generate(socket, mode, source \\ :step_input) do
    %{flow: flow, node: node, current_user: user} = socket.assigns

    with {:ok, body, side} <- source_body(flow, node, source),
         {:ok, starter} <- starter(node, body, side, mode) do
      settings = Editor.with_starter_settings(current_settings(socket), starter)

      case FlowState.save_step(flow, node, settings, user) do
        {:ok, _how} ->
          {:ok, socket |> assign(:message, nil) |> reported(settings), settings}

        {:error, why} ->
          Logger.warning(
            "PipelinesLive.FlowStepEditor: the starter of #{node.path} not saved: #{inspect(why)}"
          )

          {:error, socket, "it could not be saved"}
      end
    else
      {:error, why} ->
        Logger.info("PipelinesLive.FlowStepEditor: no starter for #{node.path}: #{why}")
        {:error, socket, why}
    end
  end

  defp source_body(flow, node, :step_input), do: FlowState.step_input(flow, node)

  # The step reads its own side whatever body it is built from.
  defp source_body(flow, node, source) when source in [:request, :response] do
    side = Draft.side_atom(node.side)

    case FlowState.recorded_body(flow, source) do
      {:ok, body} -> {:ok, body, side}
      {:error, why} -> {:error, why}
    end
  end

  defp starter(node, body, side, mode) do
    case StepEditing.starter(node.plugin, body, side, mode) do
      {:ok, starter} -> {:ok, starter}
      :error -> {:error, "the #{side} body is empty"}
    end
  end

  # A step just added: its plugin's starter, once, as soon as the dry run
  # reaches it, while its settings are still the ones it was added with.
  defp generate_due(%{assigns: %{editing?: true, node: node, flow: flow}} = socket) do
    if flow.starter_due == node.path and socket.assigns.auto_generated != node.step_id and
         StepEditing.starter?(node.plugin) and as_added?(current_settings(socket), node) do
      case generate(socket, :full_body) do
        {:ok, socket, settings} ->
          send_update(editor(node), %{
            id: "#{socket.assigns.id}-plugin-#{socket.assigns.generation}",
            settings: settings
          })

          assign(socket, :auto_generated, node.step_id)

        # Not reached yet: the next dry run tries again.
        {:error, socket, _why} ->
          socket
      end
    else
      socket
    end
  end

  defp generate_due(socket), do: socket

  defp as_added?(settings, node) do
    initial = StepEditing.initial_settings(node.plugin, Draft.side_atom(node.side))
    Map.take(settings, Map.keys(initial)) == initial
  end

  # The step's settings as the editor last reported them, else as drawn.
  defp current_settings(%{assigns: %{latest: %{} = latest}}), do: latest

  defp current_settings(%{assigns: %{node: node}}),
    do: Draft.editor_settings(node.plugin, node.settings, node.side)

  # Settings the step editor holds now, on their way into the draft.
  defp reported(socket, settings) do
    assign(socket,
      latest: settings,
      unseen: socket.assigns.unseen ++ [drawn_settings(settings, socket.assigns.node)]
    )
  end

  # The flow draws the step differently, unlocked. What the editor reported
  # is its own change coming back, with the ones before it (a draw shows
  # the draft as it is, so it can skip some); the editor stays as it is.
  # Anything else is someone else's, and the editor takes it.
  defp draft_moved(socket, node) do
    case Enum.split_while(socket.assigns.unseen, &(&1 != node.settings)) do
      {_earlier, [_echo | later]} -> assign(socket, :unseen, later)
      {_all, []} -> assign(socket, latest: nil, unseen: [])
    end
  end

  # `settings` as the flow's node carries them.
  defp drawn_settings(settings, node), do: Draft.strip_direction(node.plugin, settings)

  defp reset(socket, step, message) do
    assign(socket,
      step: step,
      message: message,
      latest: nil,
      unseen: [],
      generation: socket.assigns.generation + 1
    )
  end

  # Unlocked: the flow in edit mode, on a step of its own pipeline.
  defp editing?(%{flow: flow, node: node, can_write?: can_write?}),
    do: can_write? and flow.editing? and node.pipeline_id == to_string(flow.pipeline.id)

  # Enter in the form: its fields send their own changes, so a submit
  # does nothing (LiveView keeps the browser from submitting it).
  @impl true
  def handle_event("noop", _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    errors = settings_errors(assigns.flow, assigns.node)

    assigns =
      assign(assigns,
        editor: editor(assigns.node),
        plugin_module: plugin_module(assigns.node),
        errors: errors,
        unplaced_errors: Enum.reject(errors, &LocationPicker.role_of_error/1),
        configured_entries:
          if(Map.has_key?(assigns, :node) and is_map(assigns.node),
            do: configured_by(assigns.configured_by, assigns.flow, assigns.node),
            else: []
          )
      )

    ~H"""
    <section id={@id} data-save-errors={@errors != [] && "true"}>
      <div class="mb-1.5 flex items-center gap-2">
        <h3 class="alternera-flow-details-heading mb-0 flex-1">Configuration</h3>
        <span
          :if={@editor != nil}
          id={"#{@id}-state"}
          class="text-[11px] text-gray-500 dark:text-gray-400"
        >
          {lock_text(@editing?, @flow, @node)}
        </span>
      </div>

      <%!-- A refused save's messages about the settings, as the pipeline
           editor shows them on the step's card; one about a From or To
           shows at its row instead, as the plugin editor marks what it
           knows (`errors`). --%>
      <StepFields.step_errors id={"#{@id}-save-errors"} errors={@unplaced_errors} />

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
          <%!-- In a form, as in the pipeline editor: a plugin editor's
               fields send their own `phx-change`, which LiveView sends
               only from inside one. Enter submits nothing. --%>
          <%!-- `TemplateValues` (assets/js/hooks/template_values.js)
               shows, on hovering a field that holds a template, what it
               gave in the dry run (`FlowState.template_values/2`). --%>
          <form
            id={"#{@id}-form"}
            phx-submit="noop"
            phx-target={@myself}
            phx-hook="TemplateValues"
            data-template-values={template_values_json(@flow, @node)}
            data-template-source={FlowState.templates_source(@flow)}
          >
            <fieldset
              data-locked={to_string(not @editing?)}
              disabled={not @editing?}
              class="min-w-0 border-0 p-0"
            >
              <.live_component
                module={module}
                id={"#{@id}-plugin-#{@generation}"}
                prefix={"#{@id}-#{@generation}"}
                node_key={@node.path}
                plugin={@node.plugin}
                section={@node.side}
                settings={@latest || Draft.editor_settings(@node.plugin, @node.settings, @node.side)}
                errors={@errors}
                setting_errors={
                  StepFields.setting_errors(
                    @plugin_module,
                    @latest || Draft.editor_settings(@node.plugin, @node.settings, @node.side),
                    @errors
                  )
                }
                plugin_module={@plugin_module}
                tenant_id={@flow.tenant_id}
                read_only={not @editing?}
                json_paths={FlowState.json_paths(@flow)}
                name_hints={@name_hints}
                played_header_names={[]}
                step_input?={@editing? and StepEditing.starter?(@node.plugin)}
                input_as_recorded?={false}
                starter={nil}
                pipelines={@call_targets || []}
                pipeline_id={@node.pipeline_id}
                calls_back={MapSet.new()}
                granted_clients={@clients || []}
                editing_in={%{node: nil, participants: []}}
                steps_before={@steps_before}
                step_id={@node.step_id}
                cache_ids={[]}
                store_names={@store_names || []}
                current_user_id={@current_user && @current_user.id}
                api_definitions={@api_definitions || []}
                shared_names={shared_names(@shared_names, @flow, @node)}
                configured={
                  ConfiguredByList.configured(
                    @configured_entries,
                    @latest || Draft.editor_settings(@node.plugin, @node.settings, @node.side),
                    @node.plugin
                  )
                }
                pair={pair(@node, @flow.flow)}
                notify={@myself}
              />
              <%!-- On failure and the timeout are in the flow's details;
                   here only what the plugin's editor has for Advanced. --%>
              <StepFields.disclosure
                :if={StepBodies.advanced_editor(module)}
                id={"#{@id}-#{@generation}-advanced"}
                label="Advanced"
                error?={
                  StepBodies.advanced_refused?(
                    module,
                    StepFields.setting_errors(
                      @plugin_module,
                      @latest || Draft.editor_settings(@node.plugin, @node.settings, @node.side),
                      @errors
                    )
                  )
                }
                class="mt-2"
              >
                <StepBodies.advanced_settings
                  editor={module}
                  editor_id={"#{@id}-plugin-#{@generation}"}
                  prefix={"#{@id}-#{@generation}"}
                  settings={
                    @latest || Draft.editor_settings(@node.plugin, @node.settings, @node.side)
                  }
                />
              </StepFields.disclosure>
            </fieldset>
            <ConfiguredByList.configured_by
              id={"#{@id}-configured-by"}
              settings={@latest || Draft.editor_settings(@node.plugin, @node.settings, @node.side)}
              plugin={@node.plugin}
              entries={@configured_entries}
            />
          </form>
      <% end %>
    </section>
    """
  end

  # What a refused save says about the step's settings
  # (`FlowEditing.save_errors/2`): not its id, description, policy or
  # timeout, which the details show under their fields. On failure is a
  # field only where it is offered (`ExchangePairs.on_error_offered?/2`);
  # elsewhere its message stays here.
  defp settings_errors(flow, node) do
    own =
      if ExchangePairs.on_error_offered?(node.plugin, Map.get(node, :on_error)),
        do: ["id ", "description ", "on_error ", "timeout_ms "],
        else: ["id ", "description ", "timeout_ms "]

    flow
    |> FlowEditing.save_errors(node)
    |> Enum.reject(&String.starts_with?(&1, own))
  end

  # The earlier steps of the node's own pipeline a source may read
  # (`EditorTree.steps_before/2`), and the names that pipeline holds
  # (`Editor.with_path_hints/2`, and the fields its json parameters'
  # schemas declare, `Editor.with_input_fields/3`), as the pipeline editor
  # offers them: the
  # flow's pipeline as drawn (its draft in edit mode), a wrapper's or a
  # callee's as stored. Worked out again only when that pipeline or the
  # step changes, not on every render: it walks the whole pipeline.
  defp assign_steps_before(%{assigns: %{flow: flow, node: node}} = socket) do
    pipeline = node_pipeline(flow, Map.get(node, :pipeline_id))
    outer = outer_hints(flow, node)
    # The wrappers' inner parameters too: a refresh that changes them
    # (saved elsewhere) changes the suggestions.
    of = {Map.get(node, :step_id), pipeline, outer}

    if socket.assigns.steps_before_of == of,
      do: socket,
      else:
        assign(socket,
          steps_before_of: of,
          steps_before: steps_before(pipeline, node),
          name_hints:
            NameHints.none()
            |> Editor.with_path_hints(pipeline, outer)
            |> Editor.with_input_fields(pipeline, SchemaRegistry.lookup(flow.tenant_id, :newest))
            |> FlowEditing.with_error_hints(pipeline, Map.get(node, :step_id))
        )
  end

  defp steps_before(pipeline, node),
    do: FlowEditing.steps_before(pipeline, Map.get(node, :step_id))

  # The step's templates and what each gave in the dry run, as the
  # `TemplateValues` hook reads them: `{template: {ok: text} | {error:
  # message}}`; nil without a dry run, so the hook says nothing. As
  # recorded's come from a dry run made for them alone
  # (`FlowState.templates_source/1`), which the hook says.
  defp template_values_json(flow, node) do
    if FlowState.templates_source(flow) do
      flow
      |> FlowState.template_values(node)
      |> Map.new(fn
        {template, {:ok, text}} -> {template, %{ok: text}}
        {template, {:error, message}} -> {template, %{error: message}}
      end)
      |> Jason.encode!()
    end
  end

  # The inner parameters of the wrappers around the flow's own pipeline
  # (`flow.wrappers`, worked out on the stored pipeline: a draft document
  # is not what `Nesting` matches), the names an Outer pipeline parameter
  # target suggests; none for a step of a wrapper or a callee drawn beside it.
  defp outer_hints(flow, node) do
    if to_string(flow.pipeline.id) == to_string(Map.get(node, :pipeline_id)) do
      (Map.get(flow, :wrappers) || [])
      |> Enum.flat_map(&Declarations.names(Nesting.inner_parameters(&1.pipeline)))
      |> Enum.uniq()
    else
      []
    end
  end

  defp node_pipeline(flow, pipeline_id) do
    if to_string(flow.pipeline.id) == to_string(pipeline_id) do
      Map.get(flow, :drawn_from) || flow.pipeline
    else
      flow
      |> FlowState.frames()
      |> Enum.find_value(&(to_string(&1.pipeline.id) == to_string(pipeline_id) && &1.pipeline))
    end
  end

  defp lock_text(true, _flow, _node), do: "Changes go into the draft"

  defp lock_text(false, %{editing?: true}, _node), do: "Changed in its own pipeline's flow"

  defp lock_text(false, flow, _node) do
    if FlowEditing.can_edit?(flow), do: "Change it on Configuration", else: nil
  end

  # The step editor of a plugin step whose plugin is installed and has
  # settings to edit; nil for the rest.
  defp editor(%{kind: :step, plugin: plugin_id}) when is_binary(plugin_id) do
    with {:ok, plugin} <- StepKinds.fetch(plugin_id),
         false <- plugin in [Constructs.Continue, Constructs.Upstream] do
      StepBodies.step_editor(plugin)
    else
      _none -> nil
    end
  end

  defp editor(_node), do: nil

  # The installed plugin of a plugin step, nil for the rest.
  defp plugin_module(%{kind: :step, plugin: plugin_id}) when is_binary(plugin_id) do
    case StepKinds.fetch(plugin_id) do
      {:ok, plugin} -> plugin
      _none -> nil
    end
  end

  defp plugin_module(_node), do: nil

  defp no_editor_text(%{plugin: plugin}) when plugin in ["continue", "upstream"],
    do: "No settings: it passes the request on."

  defp no_editor_text(%{note: "not installed"}), do: "The plugin is not installed."
  defp no_editor_text(_node), do: "No settings."

  # The pair a step belongs to, as the pipeline editor hands it to the
  # step editor (`ExchangePairs.sections_pairs/1`): the opener's kind and
  # `on_refusal`, a Close's from the flow's graph. nil for any other step.
  defp pair(%{pair: %{role: :opener} = pair, plugin: plugin} = node, _graph),
    do:
      Map.merge(pair, %{
        kind: plugin,
        on_refusal: ExchangePairs.on_refusal(Map.get(node, :settings))
      })

  defp pair(%{pair: %{role: :close, id: id} = pair}, graph) do
    {kind, settings} =
      case FlowGraph.find_by_id(graph, id) do
        %{plugin: plugin} = opener -> {plugin, Map.get(opener, :settings)}
        nil -> {nil, nil}
      end

    Map.merge(pair, %{kind: kind, on_refusal: ExchangePairs.on_refusal(settings)})
  end

  defp pair(_node, _graph), do: nil

  # The step the editor is open on: its place, and which step is there.
  defp step_of(node), do: {node.path, node.step_id, node.plugin}

  # What a Call step's and a Request step's editors list, read once, and
  # the names the step editors suggest (`store_names`, `shared_names`).
  defp load_editor_context(socket) do
    socket |> load_plugin_lists() |> load_names()
  end

  defp load_names(%{assigns: assigns} = socket) do
    socket =
      if is_nil(assigns.store_names),
        do: assign(socket, :store_names, StoreRefs.tenant_names(assigns.flow.tenant_id)),
        else: socket

    socket =
      if is_nil(assigns.api_definitions) and StepSettings.lists_definitions?(assigns.node.plugin),
        do: assign(socket, :api_definitions, Editor.api_definitions(assigns.flow.tenant_id)),
        else: socket

    socket =
      if is_nil(assigns.shared_names) and StepAnalysis.shares_names?(assigns.node.plugin),
        do:
          assign(
            socket,
            :shared_names,
            FlowEditing.other_shared_names(
              assigns.flow.tenant_id,
              assigns.current_user,
              assigns.node.pipeline_id
            )
          ),
        else: socket

    load_configured_by(socket)
  end

  # The Configuration steps of the tenant's pipelines other than the
  # node's that set the node's plugin's settings, read when the plugin has
  # any to set, and again for a node of another pipeline in the flow
  # (`{pipeline_id, by_plugin}`).
  defp load_configured_by(%{assigns: %{node: node} = assigns} = socket) do
    case assigns.configured_by do
      {pipeline_id, _by_plugin} when pipeline_id == node.pipeline_id ->
        socket

      _none_or_other ->
        if configurable_plugin?(node.plugin),
          do:
            assign(
              socket,
              :configured_by,
              {node.pipeline_id,
               FlowEditing.other_configured_by(
                 assigns.flow.tenant_id,
                 assigns.current_user,
                 node.pipeline_id
               )}
            ),
          else: socket
    end
  end

  defp configurable_plugin?(plugin) do
    case PluginRegistry.fetch(plugin) do
      {:ok, module} -> Alternera.Plugin.configurable_fields(module) != []
      _none -> false
    end
  end

  # The Configuration steps that set the node's plugin's settings: the
  # other pipelines' as stored, and those before the step in its own
  # pipeline as the flow draws it.
  defp configured_by({pipeline_id, elsewhere}, flow, node) when pipeline_id == node.pipeline_id do
    {here, cut} =
      case node_pipeline(flow, Map.get(node, :pipeline_id)) do
        %{} = pipeline ->
          head? = MapSet.member?(Draft.head_step_ids(pipeline), node.step_id)

          {pipeline |> ConfiguredBy.walk() |> ConfiguredBy.before(node.step_id),
           ConfiguredBy.cut(head?, pipeline)}

        _none ->
          {[], nil}
      end

    ConfiguredBy.for_plugin(elsewhere, node.plugin, here, cut)
  end

  defp configured_by(_not_read, _flow, _node), do: []

  # The names steps of the node's plugin share gates under: the tenant's
  # other pipelines' as stored, and its own pipeline's as the flow draws it.
  defp shared_names(nil, _flow, _node), do: []

  defp shared_names(elsewhere, flow, node) do
    here =
      case node_pipeline(flow, Map.get(node, :pipeline_id)) do
        %{} = pipeline -> SharedNames.in_lists(pipeline)
        _none -> []
      end

    SharedNames.for_plugin(elsewhere, node.plugin, here)
  end

  # What the step's form lists, read once: the tenant's other pipelines,
  # which the editor contract (`Alternera.Plugin.Editor`) gives every
  # editor (a Call, For each or Async runs one; a WebAssembly module binds
  # the pipelines it calls), and the clients a Request or Async may act
  # as.
  defp load_plugin_lists(socket) do
    plugin = socket.assigns.node.plugin

    socket
    |> then(fn socket ->
      if is_nil(socket.assigns.call_targets),
        do: assign(socket, :call_targets, call_targets(socket.assigns)),
        else: socket
    end)
    |> then(fn socket ->
      if plugin in ["request", "async"] and is_nil(socket.assigns.clients),
        do:
          assign(
            socket,
            :clients,
            Client.granted_clients(socket.assigns.flow.tenant_id)
          ),
        else: socket
    end)
  end

  defp call_targets(%{flow: flow, current_user: user, node: node}) do
    Pipeline
    |> other_than(node.pipeline_id)
    |> Ash.Query.select([:id, :name, :parameters, :context, :private] ++ Flow.keys())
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

  # A new pipeline's id is its draft's, which no row holds.
  defp other_than(query, "new:" <> _uuid), do: query
  defp other_than(query, id), do: Ash.Query.filter(query, id != ^id)
end
