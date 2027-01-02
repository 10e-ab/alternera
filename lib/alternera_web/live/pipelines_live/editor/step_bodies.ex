defmodule AlterneraWeb.PipelinesLive.Editor.StepBodies do
  @moduledoc """
  The body of a node card in the pipeline editor (`PipelinesLive.Editor`),
  one per kind of node, under the card's header and its Id & description:

    * a plugin step (`step_body/1`): its plugin's editor (`step_editor/1`
      maps the plugin's `editor/0` to the LiveComponent), or why it has
      none, then its error policy and timeout behind Advanced, with what
      its editor adds there (`advanced/1`, a Script step's Memory limit
      and Starting heap); on the
      pivot, the call (`NodeCard.upstream_node/1`) and, on a bare Upstream,
      "Cache its response";
    * a choice (`choice_body/1`): its branches, each with its When
      conditions and steps, Add branch and Otherwise;
    * a try (`try_body/1`): its Try list, its catches (Errors, When, steps,
      Then) and Add catch;
    * a cache (`cache_body/1`): its settings, its two condition lists and,
      around the Upstream, its response rules, then its steps;
    * a throttle or a circuit breaker (`guard_body/1`): its settings, then
      its steps.

  A container's lists are the editor's node lists (`Sections.node_list/1`),
  so the bodies and the cards nest. Function components only: the
  editor's events go to the editor, whose `myself` each takes in `ctx`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]

  alias Alternera.Pipelines.ConfiguredBy
  alias Alternera.Pipelines.Constructs
  alias Alternera.Pipelines.SharedNames
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Plugin.Editor
  alias Alternera.Plugin.Editor.TemplateSuggestions
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.PipelinesLive.ConfiguredByList
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.Editor.Draft
  alias AlterneraWeb.PipelinesLive.Editor.NodeCard
  alias AlterneraWeb.PipelinesLive.Editor.Sections
  alias AlterneraWeb.PipelinesLive.Editor.StepFields
  alias AlterneraWeb.PipelinesLive.EditorTree
  alias AlterneraWeb.PipelinesLive.ExchangePairs
  alias AlterneraWeb.PipelinesLive.GuardText
  alias AlterneraWeb.PipelinesLive.Plugins.AuthorizeEditor
  alias AlterneraWeb.PipelinesLive.Plugins.CallEditor
  alias AlterneraWeb.PipelinesLive.Plugins.CloseEditor
  alias AlterneraWeb.PipelinesLive.Plugins.ConfigurationEditor
  alias AlterneraWeb.PipelinesLive.Plugins.FailEditor
  alias AlterneraWeb.PipelinesLive.Plugins.PassClientIdentityEditor
  alias AlterneraWeb.PipelinesLive.Plugins.PivotEditor
  alias AlterneraWeb.PipelinesLive.Plugins.RateLimitEditor
  alias AlterneraWeb.PipelinesLive.Plugins.RequestEditor
  alias AlterneraWeb.PipelinesLive.Plugins.ResourceLookupEditor
  alias AlterneraWeb.PipelinesLive.Plugins.RespondEditor
  alias AlterneraWeb.PipelinesLive.Plugins.ReturnEditor
  alias AlterneraWeb.PipelinesLive.Plugins.StoreEditor
  alias AlterneraWeb.PipelinesLive.Plugins.TransformEditor
  alias Phoenix.LiveView.TagEngine

  # The fields each subsection of a card holds, as `data-editing-field`
  # marks them inside it: who is in one of them shows on the subsection's
  # heading line (`StepFields.disclosure/1`,
  # `StepFields.section_toggle/1`). A plugin's Configuration holds its
  # settings, one field; its Help holds none.
  @advanced_fields ["on_error", "timeout_ms"]
  @settings_fields ["settings"]

  @doc """
  A plugin step's body: its error policy and timeout, then its plugin's
  editor, or why it has none.
  """
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :effective_id, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def step_body(assigns) do
    %{node: node, section: section} = assigns

    assigns =
      assigns
      |> assign(:settings, Draft.editor_settings(node.plugin, node.settings, section))
      |> assign(:played_header_names, played_header_names(assigns.ctx.run, assigns.effective_id))
      |> assign(:node_id, Map.get(node, :doc_id))

    # Who is in the step's settings, for its editor's Configuration line
    # (`StepFields.section_toggle/1`); the Advanced line's fields are the
    # card's own.
    assigns =
      assigns
      |> assign(:editing_in, %{
        node: assigns.node_id,
        participants:
          EditingPresence.in_fields(assigns.ctx.collab, assigns.node_id, @settings_fields)
      })
      |> assign(:advanced_fields, @advanced_fields)
      |> assign(:state, step_state(node.plugin))
      |> assign_advanced_editor()

    # Only a plugin step's editor shows what Configuration steps set.
    assigns =
      assign(
        assigns,
        :configured_by,
        case assigns.state do
          {:ok, plugin} when plugin not in [Constructs.Continue, Constructs.Upstream] ->
            configured_by(assigns.ctx, node)

          _other ->
            []
        end
      )

    ~H"""
    <%= case @state do %>
      <% {:ok, plugin} when plugin in [Constructs.Continue, Constructs.Upstream] -> %>
        <%!-- A pivot has no settings: its card shows the call, not the
             plugin's description, which the title already names. --%>
        <NodeCard.upstream_node
          :if={@node.key == @ctx.pivot_key}
          run={@ctx.run}
          myself={@ctx.myself}
          title={if @node.plugin == "upstream", do: nil, else: "Inner pipelines, then the upstream"}
          kind={if @node.plugin == "upstream", do: :upstream, else: :continue}
          dom_prefix={@dom_prefix}
        />
        <%!-- The bare pivot Upstream (in Implementation or its Try) can
             take a response cache around it in one click; Continue
             cannot be cached. --%>
        <div
          :if={
            @node.key == @ctx.pivot_key and @node.plugin == "upstream" and
              is_nil(@ctx.pivot_cache) and not @ctx.read_only
          }
          class="mt-2 flex items-center gap-2"
        >
          <button
            type="button"
            id={@dom_prefix <> "pipeline-upstream-add-cache"}
            phx-click="cache_upstream"
            phx-target={@ctx.myself}
            title="Wrap this Upstream in a cache container: a response cache, which replays the upstream's response on a hit"
            class="inline-flex items-center gap-1 px-2 py-1 text-xs font-medium text-indigo-700 dark:text-indigo-300 border border-indigo-300 dark:border-indigo-700 rounded hover:bg-indigo-50 dark:hover:bg-gray-700"
          >
            <.icon name="hero-circle-stack" class="w-3.5 h-3.5" /> Cache its response
          </button>
        </div>
      <% {:ok, plugin} -> %>
        <%!-- A step's settings are one field (they travel as one
             `set_settings`): the fieldset marks the plugin's whole editor
             as that field, and the others in it show on its Configuration
             line (`editing_in`, `StepFields.section_toggle/1`), or above
             it for an editor without one (`data-settings-heading` hides
             these). --%>
        <fieldset
          id={"#{@dom}-step-settings"}
          data-editing-node={Map.get(@node, :doc_id)}
          data-editing-field="settings"
          class="group/settings relative min-w-0 border-0 p-0"
        >
          <EditingPresence.in_field
            collab={@ctx.collab}
            node={Map.get(@node, :doc_id)}
            field="settings"
            class="right-0 top-0 group-has-[[data-settings-heading]]/settings:hidden"
            overlay
          />
          <.live_component
            module={step_editor(plugin)}
            id={@editor_id}
            prefix={@dom}
            node_key={@node.key}
            plugin={@node.plugin}
            section={@section}
            settings={@settings}
            errors={StepFields.settings_errors(@ctx.step_errors, @node.key)}
            tenant_id={@ctx.tenant_id}
            read_only={@ctx.read_only}
            json_paths={@ctx.json_paths}
            name_hints={step_name_hints(@ctx, @node.key)}
            played_header_names={@played_header_names}
            step_input?={@ctx.step_input?}
            input_as_recorded?={MapSet.member?(@ctx.as_recorded, @node.key)}
            starter={Map.get(@node, :generated)}
            pipelines={@ctx.call_targets}
            pipeline_id={@ctx.pipeline_id}
            calls_back={@ctx.calls_back}
            exchange_id={@ctx.exchange_id}
            granted_clients={@ctx.granted_clients}
            editing_in={@editing_in}
            steps_before={Map.get(@ctx.steps_before, @node.key, [])}
            step_id={Map.get(@ctx.info, @node.key, %{id: nil}).id}
            cache_ids={@ctx.cache_ids}
            store_names={@ctx.store_names}
            current_user_id={Map.get(@ctx, :current_user_id)}
            api_definitions={Map.get(@ctx, :api_definitions, [])}
            shared_names={
              SharedNames.for_plugin(@ctx.shared_names, @node.plugin, @ctx.shared_names_here)
            }
            configured={ConfiguredByList.configured(@configured_by, @settings, @node.plugin)}
            pair={Map.get(@ctx.pairs, @node.key)}
            setting_errors={@setting_errors}
            plugin_module={plugin}
            notify={@ctx.myself}
          />
        </fieldset>
        <ConfiguredByList.configured_by
          id={"#{@dom}-configured-by"}
          settings={@settings}
          plugin={@node.plugin}
          entries={@configured_by}
        />
        <StepFields.body_transformations_off_note
          :if={@node.key == @ctx.body_note_key and not @ctx.body_transformations?}
          dom={@dom}
          tenant_id={@ctx.tenant_id}
          over_limit={@ctx.over_limit}
        />
        <StepFields.skipped_entries dom={@dom} skipped={step_skipped(@node)} />
      <% :unavailable -> %>
        <p id={"#{@dom}-unavailable"} class="text-xs text-gray-500 dark:text-gray-300">
          The plugin "{@node.plugin}" is not installed, so this step is not applied. Remove it to save the pipeline.
        </p>
    <% end %>

    <%!-- The error policy and the timeout, behind an "Advanced" toggle
         like Id & description, under the plugin's own form: the card
         header's badge still says when a step continues on failure, so
         the policy stays in view folded. --%>
    <StepFields.disclosure
      id={"#{@dom}-advanced"}
      label="Advanced"
      fold="advanced"
      error?={
        not is_nil(StepFields.field_error(@ctx.field_errors, @node.key, :timeout_ms)) or
          advanced_refused?(@advanced_editor, @setting_errors)
      }
      class="mt-2"
      node={@node_id}
      fields={@advanced_fields}
      participants={EditingPresence.in_fields(@ctx.collab, @node_id, @advanced_fields)}
    >
      <div class="flex flex-wrap items-end gap-3">
        <%!-- A Throttle or Circuit breaker step's On refusal stands in
             for it (`ExchangePairs.on_error_offered?/2`). --%>
        <div :if={ExchangePairs.on_error_offered?(@node.plugin, Map.get(@node, :on_error))}>
          <label
            for={"#{@dom}-on-error"}
            class="block text-xs font-medium text-gray-600 dark:text-gray-300"
          >
            On failure
          </label>
          <select
            id={"#{@dom}-on-error"}
            name={"step_on_error[#{@node.key}]"}
            data-editing-node={@node_id}
            data-editing-field="on_error"
            phx-change="set_step_on_error"
            phx-target={@ctx.myself}
            title="Fail: the error goes to the nearest try, else On error, else the exchange fails. Go on: the failure is recorded and the exchange goes on."
            class="alternera-input-xs mt-1"
          >
            <%!-- Worded apart from the Continue step, which hands the
                 exchange to the next pipeline. --%>
            <option value="fail" selected={Map.get(@node, :on_error) != "continue"}>
              on failure: fail
            </option>
            <option value="continue" selected={Map.get(@node, :on_error) == "continue"}>
              on failure: go on
            </option>
          </select>
        </div>
        <div class="relative">
          <label
            for={"#{@dom}-timeout"}
            class="block text-xs font-medium text-gray-600 dark:text-gray-300"
          >
            Timeout (ms)
          </label>
          <input
            type="number"
            id={"#{@dom}-timeout"}
            name={"step_timeout[#{@node.key}]"}
            value={Map.get(@node, :timeout_ms)}
            data-editing-node={Map.get(@node, :doc_id)}
            data-editing-field="timeout_ms"
            min="1"
            max="600000"
            placeholder="10000"
            phx-change="set_step_timeout"
            phx-target={@ctx.myself}
            phx-debounce="300"
            class="alternera-input-xs mt-1 w-28"
          />
          <EditingPresence.in_field
            collab={@ctx.collab}
            node={Map.get(@node, :doc_id)}
            field="timeout_ms"
          />
        </div>
      </div>
      <%!-- Part of the plugin's settings, the one field they travel as. --%>
      <div
        :if={@advanced_editor}
        id={"#{@dom}-advanced-settings"}
        data-editing-node={@node_id}
        data-editing-field="settings"
        class="mt-3"
      >
        <.advanced_settings
          editor={@advanced_editor}
          editor_id={@editor_id}
          prefix={@dom}
          settings={@settings}
        />
      </div>
    </StepFields.disclosure>
    """
  end

  # The plugin step's editor: its DOM id, its module when it has settings
  # for the Advanced section, and what the save refused in the settings.
  defp assign_advanced_editor(%{state: {:ok, plugin}} = assigns)
       when plugin not in [Constructs.Continue, Constructs.Upstream] do
    errors = StepFields.settings_errors(assigns.ctx.step_errors, assigns.node.key)

    assign(assigns,
      editor_id: "#{assigns.dom_prefix}pipeline-step-editor-#{assigns.node.key}",
      advanced_editor: advanced_editor(step_editor(plugin)),
      setting_errors: StepFields.setting_errors(plugin, assigns.settings, errors)
    )
  end

  defp assign_advanced_editor(assigns),
    do: assign(assigns, editor_id: nil, advanced_editor: nil, setting_errors: [])

  @doc """
  `editor`, a step editor's module, when it has settings of its own for the
  Advanced section, else nil: it then exports `advanced/1`, a function
  component given `prefix`, `settings` and `target` (where its events go),
  and `advanced_keys/0`, the keys of the settings that shows.
  """
  @spec advanced_editor(module() | nil) :: module() | nil
  def advanced_editor(nil), do: nil

  def advanced_editor(editor) do
    if Code.ensure_loaded?(editor) and function_exported?(editor, :advanced, 1), do: editor
  end

  @doc "Whether `errors` (`StepFields.setting_errors/3`) hold one in those settings: the section then opens."
  @spec advanced_refused?(module() | nil, [Alternera.Plugin.SettingError.t()]) :: boolean()
  def advanced_refused?(nil, _errors), do: false

  def advanced_refused?(editor, errors),
    do: Enum.any?(errors, &(List.first(&1.key) in editor.advanced_keys()))

  @doc """
  What a step editor draws in the Advanced section (`advanced_editor/1`).
  Its events go to the editor's own component, whose root element has
  `editor_id`, which lays them over the settings as they stand.
  """
  attr :editor, :atom, required: true
  attr :editor_id, :string, required: true
  attr :prefix, :string, required: true
  attr :settings, :map, required: true

  def advanced_settings(assigns) do
    ~H"""
    {TagEngine.component(
      Function.capture(@editor, :advanced, 1),
      [prefix: @prefix, settings: @settings, target: "##{@editor_id}"],
      {__MODULE__, __ENV__.function, __ENV__.file, __ENV__.line}
    )}
    """
  end

  # The Configuration steps that may set the step's plugin's settings: the
  # other pipelines' as stored, and those before it in this one.
  defp configured_by(ctx, node) do
    id = Map.get(ctx.info, node.key, %{id: nil}).id

    ConfiguredBy.for_plugin(
      Map.get(ctx, :configured_by, %{}),
      node.plugin,
      ConfiguredBy.before(Map.get(ctx, :configured_here, []), id),
      head_cut(ctx, id)
    )
  end

  # The pipeline's place against the other pipelines' Configuration steps
  # (`ConfiguredBy.cut/2`), marked `head?` when the step `id` runs on the
  # request head.
  defp head_cut(ctx, id) do
    case Map.get(ctx, :configured_cut) do
      %{} = cut ->
        %{cut | head?: id != nil and MapSet.member?(Map.get(ctx, :head_ids, MapSet.new()), id)}

      nil ->
        nil
    end
  end

  @doc """
  A choice: under a Configuration toggle, its branches, each with its When
  conditions and steps, then Add branch and the Otherwise list; each
  branch and Otherwise fold on their own.
  """
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def choice_body(assigns) do
    assigns =
      assigns
      |> assign(:types, ConditionEditor.node_types(assigns.section))
      |> assign(:last_branch, length(assigns.node.branches) - 1)
      |> assign(:otherwise_collapsed?, Map.get(assigns.node, :otherwise_collapsed, false))
      |> assign(:meta_fields, StepFields.meta_fields())
      |> assign(:step_id, Map.get(assigns.ctx.info, assigns.node.key, %{id: nil}).id)

    ~H"""
    <%!-- Configuration folds the branches and Otherwise as other steps fold
         their settings (`StepFields.section_toggle/1`, on the client). Each
         branch and Otherwise names what is in it in the command palette
         (route, branch 2), as the step's card names the step. --%>
    <div id={"#{@dom}-configuration"} class="group/code">
      <StepFields.section_toggle id={"#{@dom}-configuration"}>
        Configuration
      </StepFields.section_toggle>
      <div
        id={"#{@dom}-configuration-content"}
        class="mt-2 space-y-3 group-data-[collapsed]/code:hidden"
      >
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Runs the first branch whose conditions all hold, else Otherwise.
        </p>
        <div
          :for={{branch, i} <- Enum.with_index(@node.branches)}
          id={"#{@dom}-branch-#{i}"}
          data-palette-scope={part_scope(@step_id, branch_id(branch) || "branch #{i + 1}")}
          data-branch={branch.key}
          data-collapsed={Map.get(branch, :collapsed, false) && "true"}
          class="pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
        >
          <div class="flex items-center justify-between gap-2">
            <StepFields.part_header
              dom={"#{@dom}-branch-#{i}"}
              part={branch}
              label={"Branch #{i + 1}"}
              id_text={branch_id(branch)}
              summary={part_summary(branch)}
              ctx={@ctx}
            />
            <button
              type="button"
              id={"#{@dom}-branch-#{i}-remove"}
              phx-click="remove_branch"
              phx-value-key={@node.key}
              phx-value-branch={branch.key}
              phx-target={@ctx.myself}
              disabled={@last_branch == 0}
              title={if @last_branch == 0, do: "A choice needs a branch", else: "Remove this branch"}
              aria-label={"Remove branch #{i + 1}"}
              class="p-1 text-red-600 hover:text-red-700 disabled:opacity-30 dark:text-red-400 dark:hover:text-red-300"
            >
              <.icon name="hero-trash" class="h-3 w-3" />
            </button>
          </div>
          <div
            id={"#{@dom}-branch-#{i}-body"}
            class={["space-y-2", Map.get(branch, :collapsed, false) && "hidden"]}
          >
            <StepFields.disclosure
              id={"#{@dom}-branch-#{i}-meta"}
              label="Id & description"
              fold="meta"
              class="mb-1"
              node={Map.get(branch, :eid)}
              fields={@meta_fields}
              participants={
                EditingPresence.in_fields(@ctx.collab, Map.get(branch, :eid), @meta_fields)
              }
            >
              <StepFields.branch_id_field
                dom={"#{@dom}-branch-#{i}"}
                branch={branch}
                collab={@ctx.collab}
                myself={@ctx.myself}
              />
              <StepFields.branch_description_field
                dom={"#{@dom}-branch-#{i}"}
                branch={branch}
                collab={@ctx.collab}
                myself={@ctx.myself}
              />
            </StepFields.disclosure>
            <.when_conditions
              dom={"#{@dom}-branch-#{i}"}
              owner={branch.key}
              conditions={branch.conditions}
              types={@types}
              steps_before={Map.get(@ctx.steps_before, @node.key, [])}
              ctx={@ctx}
              hint="all of these hold"
            />
            <.steps_heading id={"#{@dom}-branch-#{i}-steps-heading"} />
            <Sections.node_list
              nodes={branch.steps}
              list_key={branch.key}
              list_path={"#{@path}/branch:#{i}"}
              section={@section}
              ctx={@ctx}
              dom_prefix={@dom_prefix}
            />
          </div>
        </div>

        <div class="flex flex-wrap gap-2">
          <button
            type="button"
            id={"#{@dom}-add-branch"}
            phx-click="add_branch"
            phx-value-key={@node.key}
            phx-target={@ctx.myself}
            class={add_button_class()}
          >
            <.icon name="hero-plus" class="w-3 h-3" /> Add branch
          </button>
          <button
            :if={is_nil(@node.otherwise)}
            type="button"
            id={"#{@dom}-add-otherwise"}
            phx-click="add_otherwise"
            phx-value-key={@node.key}
            phx-target={@ctx.myself}
            class={add_button_class()}
          >
            <.icon name="hero-plus" class="w-3 h-3" /> Add otherwise
          </button>
        </div>

        <div
          :if={@node.otherwise}
          id={"#{@dom}-otherwise"}
          data-palette-scope={part_scope(@step_id, "otherwise")}
          class="pl-3 border-l-2 border-gray-300 dark:border-gray-600 space-y-2"
        >
          <div class="flex items-center justify-between gap-2">
            <span class="flex min-w-0 flex-1 items-center gap-1">
              <button
                type="button"
                id={"#{@dom}-otherwise-collapse"}
                phx-click="toggle_otherwise_collapsed"
                phx-value-key={@node.key}
                phx-target={@ctx.myself}
                aria-controls={"#{@dom}-otherwise-body"}
                aria-expanded={to_string(not @otherwise_collapsed?)}
                aria-label="Otherwise details"
                title={if @otherwise_collapsed?, do: "Expand", else: "Collapse"}
                class="p-0.5 -ml-0.5 text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white"
              >
                <.disclosure_chevron open={not @otherwise_collapsed?} size={:sm} />
              </button>
              <span
                id={"#{@dom}-otherwise-title"}
                phx-click="toggle_otherwise_collapsed"
                phx-value-key={@node.key}
                phx-target={@ctx.myself}
                class="min-w-0 truncate rounded px-1 -mx-1 py-0.5 cursor-pointer select-none text-xs font-semibold text-gray-700 hover:bg-gray-100 dark:text-gray-200 dark:hover:bg-gray-700"
              >
                Otherwise
                <span
                  :if={@otherwise_collapsed?}
                  id={"#{@dom}-otherwise-summary"}
                  class="ml-1 font-normal text-gray-500 dark:text-gray-400"
                >
                  {count(length(@node.otherwise), "step")}
                </span>
              </span>
            </span>
            <button
              type="button"
              id={"#{@dom}-remove-otherwise"}
              phx-click="remove_otherwise"
              phx-value-key={@node.key}
              phx-target={@ctx.myself}
              data-confirm={@node.otherwise != [] && "Remove Otherwise and its steps?"}
              aria-label="Remove otherwise"
              class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            >
              <.icon name="hero-trash" class="h-3 w-3" />
            </button>
          </div>
          <div id={"#{@dom}-otherwise-body"} class={[@otherwise_collapsed? && "hidden"]}>
            <Sections.node_list
              nodes={@node.otherwise}
              list_key={@node.key <> "/otherwise"}
              list_path={"#{@path}/otherwise"}
              section={@section}
              ctx={@ctx}
              dom_prefix={@dom_prefix}
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  A try: its Try list, then its catches, each with its Errors, When
  conditions, steps and Then, and Add catch.
  """
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def try_body(assigns) do
    assigns =
      assigns
      |> assign(:types, ConditionEditor.node_types(assigns.section))
      |> assign(:last_catch, length(assigns.node.catches) - 1)
      |> assign(:error_suggestions, Draft.catch_error_suggestions())

    ~H"""
    <div class="space-y-3">
      <div
        id={"#{@dom}-try"}
        class="pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
      >
        <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Try</span>
        <Sections.node_list
          nodes={@node.steps}
          list_key={@node.key <> "/try"}
          list_path={"#{@path}/try"}
          section={@section}
          ctx={@ctx}
          dom_prefix={@dom_prefix}
        />
      </div>

      <div
        :for={{handler, i} <- Enum.with_index(@node.catches)}
        id={"#{@dom}-catch-#{i}"}
        data-catch={handler.key}
        data-collapsed={Map.get(handler, :collapsed, false) && "true"}
        class="pl-3 border-l-2 border-amber-300 dark:border-amber-700 space-y-2"
      >
        <div class="flex items-center justify-between gap-2">
          <StepFields.part_header
            dom={"#{@dom}-catch-#{i}"}
            part={handler}
            label={"Catch #{i + 1}"}
            summary={part_summary(handler)}
            ctx={@ctx}
          />
          <button
            type="button"
            id={"#{@dom}-catch-#{i}-remove"}
            phx-click="remove_catch"
            phx-value-key={@node.key}
            phx-value-catch={handler.key}
            phx-target={@ctx.myself}
            disabled={@last_catch == 0}
            title={if @last_catch == 0, do: "A try needs a catch", else: "Remove this catch"}
            aria-label={"Remove catch #{i + 1}"}
            class="p-1 text-red-600 hover:text-red-700 disabled:opacity-30 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
        <div
          id={"#{@dom}-catch-#{i}-body"}
          class={["space-y-2", Map.get(handler, :collapsed, false) && "hidden"]}
        >
          <div class="relative">
            <label
              for={"#{@dom}-catch-#{i}-errors"}
              class="block text-xs font-medium text-gray-600 dark:text-gray-300"
            >
              Errors
            </label>
            <%!-- The error types, as a comma-separated list. --%>
            <.suggest_input
              id={"#{@dom}-catch-#{i}-errors"}
              name={"catch_errors[#{handler.key}]"}
              value={handler.errors}
              suggestions={@error_suggestions}
              mode="list"
              data-editing-node={Map.get(handler, :eid)}
              data-editing-field="errors"
              placeholder="Any error (or e.g. timeout, not_found)"
              spellcheck="false"
              phx-change="set_catch_errors"
              phx-target={@ctx.myself}
              phx-debounce="300"
              class="alternera-input-sm w-full font-mono"
              wrapper_class="mt-1"
            />
            <EditingPresence.in_field
              collab={@ctx.collab}
              node={Map.get(handler, :eid)}
              field="errors"
            />
          </div>
          <.when_conditions
            dom={"#{@dom}-catch-#{i}"}
            owner={handler.key}
            conditions={handler.conditions}
            types={@types}
            steps_before={Map.get(@ctx.steps_before, @node.key, [])}
            ctx={@ctx}
            hint="all of these hold"
          />
          <.steps_heading id={"#{@dom}-catch-#{i}-steps-heading"} label="Run" />
          <Sections.node_list
            nodes={handler.steps}
            list_key={handler.key}
            list_path={"#{@path}/catch:#{i}"}
            section={@section}
            ctx={@ctx}
            dom_prefix={@dom_prefix}
          />
          <div class="flex flex-wrap items-center gap-2">
            <label
              for={"#{@dom}-catch-#{i}-then"}
              class="text-xs font-medium text-gray-600 dark:text-gray-300"
            >
              Then
            </label>
            <select
              id={"#{@dom}-catch-#{i}-then"}
              name={"catch_then[#{handler.key}]"}
              data-editing-node={Map.get(handler, :eid)}
              data-editing-field="then"
              phx-change="set_catch_then"
              phx-target={@ctx.myself}
              class="alternera-input-xs"
            >
              <%!-- Worded apart from the Continue step. --%>
              <option value="continue" selected={handler.then == "continue"}>Go on</option>
              <option value="propagate" selected={handler.then == "propagate"}>Propagate</option>
            </select>
            <span class="text-xs text-gray-500 dark:text-gray-300">
              {if handler.then == "propagate",
                do: "the error goes on to the enclosing try, else On error",
                else: "the steps after the try run"}
            </span>
          </div>
        </div>
      </div>

      <button
        type="button"
        id={"#{@dom}-add-catch"}
        phx-click="add_catch"
        phx-value-key={@node.key}
        phx-target={@ctx.myself}
        class={add_button_class()}
      >
        <.icon name="hero-plus" class="w-3 h-3" /> Add catch
      </button>
    </div>
    """
  end

  @doc """
  A cache: what it does, its settings (one input per `set_cache` field,
  each blank at its default, which Key says under it), its two condition lists edited like a
  branch's When, then its steps.
  """
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def cache_body(assigns) do
    assigns =
      assigns
      |> assign(:types, ConditionEditor.node_types(assigns.section))
      |> assign(:steps_before, Map.get(assigns.ctx.steps_before, assigns.node.key, []))
      |> assign(:id, Map.get(assigns.ctx.info, assigns.node.key, %{id: nil}).id || "<id>")

    assigns =
      assign(
        assigns,
        :key_suggestions,
        TemplateSuggestions.for_cache_key(%{
          name_hints: step_name_hints(assigns.ctx, assigns.node.key),
          steps_before: assigns.steps_before
        })
      )

    ~H"""
    <div class="space-y-3">
      <p id={"#{@dom}-cache-help"} class="text-xs text-gray-500 dark:text-gray-300">
        On a miss its steps run and what they did is kept; on a hit it is replayed without running them. Read
        <code class="font-mono">{"${steps.#{@id}.status}"}</code>
        (hit, miss or bypass), <code class="font-mono">.key</code>,
        <code class="font-mono">.age</code>
        and <code class="font-mono">.reason</code>. A cache cannot hold Continue; alone around the Upstream step in Implementation (or in a Try there) it is a response cache.
      </p>
      <div id={"#{@dom}-cache-settings"} class="grid grid-cols-1 md:grid-cols-4 gap-3">
        <.cache_field
          node={@node}
          dom={@dom}
          field="key"
          label="Key"
          value={@node.cache_key}
          placeholder={TemplateSuggestions.cache_key_placeholder()}
          hint={TemplateSuggestions.cache_key_hint()}
          mode="template"
          suggestions={@key_suggestions}
          wide
          mono
          ctx={@ctx}
        />
        <.cache_field
          node={@node}
          dom={@dom}
          field="store"
          label="Store"
          value={@node.store}
          placeholder="its own entries"
          suggestions={Map.get(@ctx, :store_names, [])}
          mono
          ctx={@ctx}
        />
        <.cache_field
          node={@node}
          dom={@dom}
          field="ttl"
          label="TTL (seconds)"
          type="number"
          min="0"
          value={@node.ttl}
          placeholder="store default"
          ctx={@ctx}
        />
        <.cache_field
          node={@node}
          dom={@dom}
          field="wait_ms"
          label="Wait (ms)"
          type="number"
          min="0"
          max="60000"
          value={@node.wait_ms}
          placeholder="default"
          ctx={@ctx}
        />
        <.cache_field
          :for={
            {field, label} <- [
              {"max_entries", "Max entries"},
              {"max_value_bytes", "Max value (bytes)"},
              {"max_bytes", "Max total (bytes)"}
            ]
          }
          node={@node}
          dom={@dom}
          field={field}
          label={label}
          type="number"
          min="1"
          value={Map.get(@node.limits, field, "")}
          placeholder="store default"
          ctx={@ctx}
        />
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Key is a template; blank, the request's method, scheme, host, port, path and query. A TTL of 0 never expires. Store names a tenant store to share entries in; blank, the cache keeps entries of its own. Wait is how long a request waits for the same key's run already under way (up to 60000).
      </p>
      <.when_conditions
        dom={"#{@dom}-skip-lookup"}
        owner={EditorTree.cache_condition_owner(@node, :skip_lookup_when)}
        conditions={@node.skip_lookup_when}
        types={@types}
        steps_before={@steps_before}
        ctx={@ctx}
        label="Skip the lookup when"
        note="When these all hold, the steps run without a lookup (bypass)."
      />
      <.when_conditions
        dom={"#{@dom}-store-when"}
        owner={EditorTree.cache_condition_owner(@node, :store_when)}
        conditions={@node.store_when}
        types={@types}
        steps_before={@steps_before}
        ctx={@ctx}
        label="Keep only when"
        note="After a miss, what the steps did is kept only when these all hold; none, it is always kept."
      />
      <.cache_response_rules
        :if={EditorTree.pivot_cache?(@node)}
        node={@node}
        dom={@dom}
        path={@path}
        unwrap?={match?(%{key: key} when key == @node.key, @ctx.pivot_cache)}
        ctx={@ctx}
        dom_prefix={@dom_prefix}
      />
      <div
        id={"#{@dom}-cache"}
        class="pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
      >
        <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Steps</span>
        <Sections.node_list
          nodes={@node.steps}
          list_key={@node.key <> "/cache"}
          list_path={"#{@path}/cache"}
          section={@section}
          ctx={@ctx}
          dom_prefix={@dom_prefix}
        />
      </div>
    </div>
    """
  end

  @doc """
  A throttle or a circuit breaker: what it does, its settings (one input
  per `set_guard` field, each blank at its default, shown as the
  placeholder; a breaker's outcomes as checkboxes), then its steps.
  """
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def guard_body(assigns) do
    kind = assigns.node.kind
    guard = assigns.node.guard

    assigns =
      assign(assigns,
        kind: kind,
        segment: Atom.to_string(kind),
        guard: guard,
        fields: GuardText.fields(kind),
        counted: GuardText.failures_counted(guard["on"]),
        # Steps and containers of this kind that give the same name share
        # a gate, so the names in use are offered (`SharedNames`).
        name_suggestions:
          assigns.ctx
          |> Map.get(:shared_names, %{})
          |> SharedNames.for_plugin(
            Atom.to_string(kind),
            Map.get(assigns.ctx, :shared_names_here, [])
          )
          |> Editor.shared_name_suggestions()
      )

    ~H"""
    <div class="space-y-3">
      <p id={"#{@dom}-guard-help"} class="text-xs text-gray-500 dark:text-gray-300">
        {GuardText.help(@kind)}
      </p>
      <div id={"#{@dom}-guard-settings"} class="grid grid-cols-1 md:grid-cols-4 gap-3">
        <%= for {field, label, input} <- @fields do %>
          <%= case input do %>
            <% :text -> %>
              <.guard_field
                node={@node}
                dom={@dom}
                field={field}
                label={label}
                value={@guard[field] || ""}
                placeholder={GuardText.placeholder(@kind, field)}
                suggestions={if(field == "name", do: @name_suggestions)}
                mono
                ctx={@ctx}
              />
            <% :number -> %>
              <.guard_field
                node={@node}
                dom={@dom}
                field={field}
                label={label}
                type="number"
                min={elem(GuardText.range(field), 0)}
                max={elem(GuardText.range(field), 1)}
                value={@guard[field] || ""}
                placeholder={GuardText.placeholder(@kind, field)}
                ctx={@ctx}
              />
            <% :failures -> %>
              <fieldset id={"#{@dom}-guard-#{field}"} class="md:col-span-4">
                <legend class="block text-xs font-medium text-gray-600 dark:text-gray-300">
                  {label}
                </legend>
                <div class="mt-1 flex flex-wrap items-center gap-4">
                  <label
                    :for={{outcome, outcome_label} <- GuardText.failure_options()}
                    class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
                  >
                    <input
                      type="hidden"
                      name={"guard_on[#{@node.key}][#{outcome}]"}
                      value="false"
                    />
                    <input
                      type="checkbox"
                      id={"#{@dom}-guard-on-#{outcome}"}
                      name={"guard_on[#{@node.key}][#{outcome}]"}
                      value="true"
                      checked={outcome in @counted}
                      disabled={@counted == [outcome]}
                      title={@counted == [outcome] && "A breaker counts at least one outcome"}
                      data-editing-node={Map.get(@node, :doc_id)}
                      data-editing-field="on"
                      phx-change="set_guard_on"
                      phx-target={@ctx.myself}
                      class="alternera-check"
                    /> {outcome_label}
                  </label>
                </div>
              </fieldset>
          <% end %>
        <% end %>
      </div>
      <div
        id={"#{@dom}-#{@segment}"}
        class="pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
      >
        <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Steps</span>
        <Sections.node_list
          nodes={@node.steps}
          list_key={@node.key <> "/" <> @segment}
          list_path={"#{@path}/#{@segment}"}
          section={@section}
          ctx={@ctx}
          dom_prefix={@dom_prefix}
        />
      </div>
    </div>
    """
  end

  # One throttle or breaker setting: a plain input under its label
  # (`guard_field[<node key>][<field>]`), sent on its own as
  # `set_guard_field`, as a cache's `cache_field/1`.
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: ""
  attr :type, :string, default: "text"
  attr :mono, :boolean, default: false
  attr :ctx, :map, required: true
  attr :suggestions, :any, default: nil, doc: "what a text field suggests (`SuggestInput`)"
  attr :mode, :string, default: "value", doc: "the `SuggestInput` mode"
  attr :rest, :global, include: ~w(placeholder min max)

  defp guard_field(assigns) do
    ~H"""
    <div class="relative">
      <label
        for={"#{@dom}-guard-#{@field}"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        {@label}
      </label>
      <.suggest_input
        :if={@suggestions}
        id={"#{@dom}-guard-#{@field}"}
        name={"guard_field[#{@node.key}][#{@field}]"}
        value={@value}
        mode={@mode}
        suggestions={@suggestions}
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field={@field}
        spellcheck="false"
        phx-change="set_guard_field"
        phx-target={@ctx.myself}
        phx-debounce="300"
        class={["alternera-input-sm w-full", @mono && "font-mono"]}
        wrapper_class="mt-1"
        {@rest}
      />
      <input
        :if={!@suggestions}
        type={@type}
        id={"#{@dom}-guard-#{@field}"}
        name={"guard_field[#{@node.key}][#{@field}]"}
        value={@value}
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field={@field}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_guard_field"
        phx-target={@ctx.myself}
        phx-debounce="300"
        class={[
          "alternera-input-sm mt-1 w-full",
          @mono && "font-mono"
        ]}
        {@rest}
      />
      <EditingPresence.in_field collab={@ctx.collab} node={Map.get(@node, :doc_id)} field={@field} />
    </div>
    """
  end

  @doc """
  The steps of an inline For each, under its settings: the lane a cache
  draws around its steps (`cache_body/1`), on the side they run on.
  """
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def inline_steps(assigns) do
    ~H"""
    <div
      id={"#{@dom}-#{EditorTree.scope_segment(@node)}"}
      class="mt-3 pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
    >
      <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Steps</span>
      <Sections.node_list
        nodes={Map.get(@node, :steps, [])}
        list_key={EditorTree.scope_key(@node)}
        list_path={"#{@path}/#{EditorTree.scope_segment(@node)}"}
        section={EditorTree.scope_side(@node, @section)}
        ctx={@ctx}
        dom_prefix={@dom_prefix}
      />
    </div>
    """
  end

  # A response cache's rules (`"response"`): the statuses it keeps, as
  # text (`set_cache_field`), and its three yes/no rules
  # (`set_cache_rule`). Shown only on a cache around the Upstream step;
  # on the one around the pivot (`unwrap?`), with "Remove the cache".
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :unwrap?, :boolean, default: false
  attr :ctx, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp cache_response_rules(assigns) do
    assigns =
      assign(assigns, :rules, [
        {"cache_authorized", "Cache authorized requests"},
        {"allow_set_cookie", "Allow Set-Cookie"},
        {"status_header", "Add X-Cache-Status"}
      ])

    ~H"""
    <div id={"#{@dom}-cache-response"} class="space-y-2">
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Response rules</span>
        <%!-- Undoes the Upstream card's "Cache its response": the cache
             goes, its Upstream stays where it stood. --%>
        <button
          :if={@unwrap? and not @ctx.read_only}
          type="button"
          id={"#{@dom_prefix}pipeline-cache-unwrap-#{EditorTree.dom(@path)}"}
          phx-click="uncache_upstream"
          phx-value-key={@node.key}
          phx-target={@ctx.myself}
          title="Remove this cache and keep its Upstream step, uncached"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
        >
          <.icon name="hero-x-mark" class="w-3.5 h-3.5" /> Remove the cache
        </button>
      </div>
      <div class="grid grid-cols-1 md:grid-cols-4 gap-3">
        <.cache_field
          node={@node}
          dom={@dom}
          field="statuses"
          label="Statuses"
          value={@node.response["statuses"]}
          placeholder="200, 203, 204, 301, 404, 410"
          wide
          mono
          ctx={@ctx}
        />
      </div>
      <div class="flex flex-wrap items-center gap-4">
        <label
          :for={{rule, label} <- @rules}
          class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
        >
          <input type="hidden" name={"cache_rule[#{@node.key}][#{rule}]"} value="false" />
          <input
            type="checkbox"
            id={"#{@dom}-cache-#{rule}"}
            name={"cache_rule[#{@node.key}][#{rule}]"}
            value="true"
            checked={@node.response[rule] == true}
            data-editing-node={Map.get(@node, :doc_id)}
            data-editing-field="response"
            phx-change="set_cache_rule"
            phx-target={@ctx.myself}
            class="alternera-check"
          /> {label}
        </label>
      </div>
      <p id={"#{@dom}-cache-response-help"} class="text-xs text-gray-500 dark:text-gray-300">
        A response cache stores the upstream's response as it came; Before and After run on every request, a hit carries <code class="font-mono">Age</code>. Statuses are the ones kept (blank, the default); a body over the cache's value limit is not kept, nor yet a streamed one.
      </p>
    </div>
    """
  end

  # One cache setting: a plain input under its label (`cache_field[<cache
  # key>][<field>]`), sent on its own as `set_cache_field`.
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: ""
  attr :type, :string, default: "text"
  attr :wide, :boolean, default: false
  attr :mono, :boolean, default: false
  attr :ctx, :map, required: true
  attr :suggestions, :any, default: nil, doc: "what a text field suggests (`SuggestInput`)"
  attr :mode, :string, default: "value", doc: "the `SuggestInput` mode"
  attr :hint, :string, default: nil, doc: "a line under the field"
  attr :rest, :global, include: ~w(placeholder min max)

  defp cache_field(assigns) do
    ~H"""
    <div class={["relative", @wide && "md:col-span-2"]}>
      <label
        for={"#{@dom}-cache-#{@field}"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        {@label}
      </label>
      <.suggest_input
        :if={@suggestions}
        id={"#{@dom}-cache-#{@field}"}
        name={"cache_field[#{@node.key}][#{@field}]"}
        value={@value}
        mode={@mode}
        suggestions={@suggestions}
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field={@field}
        spellcheck="false"
        phx-change="set_cache_field"
        phx-target={@ctx.myself}
        phx-debounce="300"
        class={["alternera-input-sm w-full", @mono && "font-mono"]}
        wrapper_class="mt-1"
        {@rest}
      />
      <input
        :if={!@suggestions}
        type={@type}
        id={"#{@dom}-cache-#{@field}"}
        name={"cache_field[#{@node.key}][#{@field}]"}
        value={@value}
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field={@field}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_cache_field"
        phx-target={@ctx.myself}
        phx-debounce="300"
        class={[
          "alternera-input-sm mt-1 w-full",
          @mono && "font-mono"
        ]}
        {@rest}
      />
      <p
        :if={@hint}
        id={"#{@dom}-cache-#{@field}-hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300 break-words"
      >
        {@hint}
      </p>
      <EditingPresence.in_field collab={@ctx.collab} node={Map.get(@node, :doc_id)} field={@field} />
    </div>
    """
  end

  # A branch's or catch's When: the condition editor with its picker.
  attr :dom, :string, required: true
  attr :owner, :string, required: true
  attr :conditions, :map, required: true
  attr :types, :list, required: true
  attr :steps_before, :list, default: []
  attr :ctx, :map, required: true
  attr :label, :string, default: "When"
  attr :note, :string, default: nil
  attr :hint, :string, default: nil

  defp when_conditions(assigns) do
    ~H"""
    <div
      id={"#{@dom}-when"}
      class="space-y-1 rounded-md border border-gray-200 bg-gray-50 p-2 dark:border-gray-700 dark:bg-gray-900/40"
    >
      <div class="flex flex-wrap items-center gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-gray-700 dark:text-gray-200">
          {@label}
        </span>
        <span :if={@hint} class="text-xs text-gray-500 dark:text-gray-400">{@hint}</span>
        <ConditionEditor.picker
          id={"#{@dom}-add-condition"}
          owner={@owner}
          types={@types}
          target={@ctx.myself}
          aria_label={"Add a #{@label} condition"}
        />
      </div>
      <p :if={@note} class="text-xs text-gray-500 dark:text-gray-300">{@note}</p>
      <p :if={@conditions == %{}} class="text-xs text-gray-500 dark:text-gray-300">
        No conditions.
      </p>
      <ConditionEditor.rows
        text_event="keyup"
        id_prefix={@ctx.dom_prefix <> "pipeline-condition-"}
        conditions={@conditions}
        target={@ctx.myself}
        client_options={@ctx.client_options}
        editing_field="condition"
        steps_before={@steps_before}
      >
        <:presence :let={{_key, condition}}>
          <StepFields.condition_presence collab={@ctx.collab} condition={condition} />
        </:presence>
      </ConditionEditor.rows>
    </div>
    """
  end

  # The heading over a branch's or catch's steps, under its When box: what
  # runs once the conditions hold. A catch says just "Run": its own Then
  # field follows the steps.
  attr :id, :string, required: true
  attr :label, :string, default: "Then run"

  defp steps_heading(assigns) do
    ~H"""
    <div
      id={@id}
      class="pt-1 text-xs font-semibold uppercase tracking-wide text-gray-700 dark:text-gray-200"
    >
      {@label}
    </div>
    """
  end

  # The response header names of a step's played call or saved output
  # (its record, `SavedStepOutputs.shown/2`), for a To row's key suggestions;
  # [] when it has none. Names only, never values.
  defp played_header_names(%{outputs: %{} = outputs}, step_id) when is_binary(step_id) do
    case get_in(outputs, [step_id, :record, "response", "headers"]) do
      headers when is_list(headers) -> for [name, _value] <- headers, is_binary(name), do: name
      _none -> []
    end
  end

  defp played_header_names(_run, _step_id), do: []

  defp step_skipped(%{stored: %{settings: settings, skipped: skipped}, settings: settings}),
    do: skipped

  defp step_skipped(_step), do: []

  defp step_state(id) do
    case StepKinds.fetch(id) do
      {:ok, plugin} -> {:ok, plugin}
      :error -> :unavailable
    end
  end

  # A plugin names its step editor (`editor/0`, `t:Alternera.Plugin.editor/0`):
  # `{:builtin, id}` for one the proxy holds, whose LiveComponent is here, on
  # the web side (clauses rather than a module attribute, so the editors are
  # runtime references, not compile-time ones), or the plugin's own
  # LiveComponent module, passed on. A builtin id without a clause fails here,
  # not somewhere in the render.
  @doc "The LiveComponent that edits a plugin's settings (`plugin.editor/0`)."
  @spec step_editor(module()) :: module()
  def step_editor(plugin), do: editor_module(plugin.editor())

  defp editor_module({:builtin, :pass_client_identity}), do: PassClientIdentityEditor
  defp editor_module({:builtin, :authorize}), do: AuthorizeEditor
  defp editor_module({:builtin, :call}), do: CallEditor
  defp editor_module({:builtin, :close}), do: CloseEditor
  defp editor_module({:builtin, :configuration}), do: ConfigurationEditor
  defp editor_module({:builtin, :fail}), do: FailEditor
  defp editor_module({:builtin, :pivot}), do: PivotEditor
  defp editor_module({:builtin, :rate_limit}), do: RateLimitEditor
  defp editor_module({:builtin, :request}), do: RequestEditor
  defp editor_module({:builtin, :resource_lookup}), do: ResourceLookupEditor
  defp editor_module({:builtin, :respond}), do: RespondEditor
  defp editor_module({:builtin, :return}), do: ReturnEditor
  defp editor_module({:builtin, :store}), do: StoreEditor
  defp editor_module({:builtin, :transform}), do: TransformEditor
  defp editor_module(module) when is_atom(module) and not is_nil(module), do: module

  # What a folded branch or catch holds.
  defp part_summary(part) do
    conditions = map_size(Map.get(part, :conditions) || %{})
    steps = length(Map.get(part, :steps) || [])
    "#{count(conditions, "condition")} · #{count(steps, "step")}"
  end

  defp count(0, noun), do: "no #{noun}s"
  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  # A branch's own id, a slug like a node's, to tell the branches of a
  # choice apart in the editor; nil when blank.
  defp part_scope(nil, part), do: part
  defp part_scope(step_id, part), do: "#{step_id}, #{part}"

  defp branch_id(branch) do
    case String.trim(Map.get(branch, :step_id) || "") do
      "" -> nil
      id -> id
    end
  end

  # The small outlined buttons of a container (Add branch, Add otherwise,
  # Add catch).
  defp add_button_class,
    do:
      "inline-flex items-center gap-1 px-2 py-1 text-xs font-medium rounded border border-gray-300 text-gray-700 hover:bg-gray-100 dark:border-gray-600 dark:text-gray-200 dark:hover:bg-gray-700"

  # The pipeline's names, and the handled error's fields for a step inside
  # a Try's catch or On error (`EditorTree.error_handling_keys/1`), which
  # its template fields offer as `${error.<field>}`.
  defp step_name_hints(ctx, key) do
    if MapSet.member?(Map.get(ctx, :error_keys, MapSet.new()), key),
      do: Map.put(ctx.name_hints, :error, TemplateSuggestions.error_hints()),
      else: ctx.name_hints
  end
end
