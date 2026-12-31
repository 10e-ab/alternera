defmodule AlterneraWeb.PipelinesLive.FlowSummary do
  @moduledoc """
  The flow's Summary: what the pipeline is, beside what its steps do. Its
  settings, one card whose click opens them (`FlowPipelinePanel`) and the
  only place that says Enabled; the pipelines around it (Called by for a
  private one, Wrapped by, Calls); its triggers; its API operations; and the
  statuses a client may get back. The lists name things and link to them;
  changing them is the settings panel's.

  On the page it stands under the sections in the sidebar (`place:
  :sidebar`, `Components.SidebarSummary`). A Workbench tab has no sidebar, so it is a rail left of the
  canvas there (`:rail`), which the `FlowCanvas` hook folds. Not in Parallel
  and Text, where the editor's Details column holds the same.

  A component of its own, as `FlowSections` is: the flow's state changes with
  every draft change and dry run, and only what `build/1` says of it is
  compared and sent. The API definitions are read when the pipeline changes
  and on `refresh/1`, the possible responses when the pipeline drawn does.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.SidebarSummary, only: [sidebar_summary: 1]

  require Logger

  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.ApiDefinitions.PipelineStatus
  alias Alternera.Pipelines.ContextDeclarations
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Nesting
  alias AlterneraWeb.Components.SidebarSummary
  alias AlterneraWeb.PipelinesLive.ClampBox
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowHistoryPanel
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTriggers
  alias AlterneraWeb.PipelinesLive.ResponsesList
  alias AlterneraWeb.PipelinesLive.TriggersTab
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.TriggerItem

  @doc "The Summary's component id under the flow `flow_id`, for `refresh/1`."
  @spec summary_id(String.t()) :: String.t()
  def summary_id(flow_id), do: flow_id <> "-summary"

  @doc "Reads the API definitions of the Summary of `flow_id` again (`ApiDefinitions.topic/1`)."
  @spec refresh(String.t()) :: :ok
  def refresh(flow_id),
    do: send_update(__MODULE__, id: summary_id(flow_id), refresh: true)

  @doc "Whether the flow has a Summary: once read, and not where the editor's Details column is."
  @spec shown?(map() | nil) :: boolean()
  def shown?(nil), do: false
  def shown?(state), do: not FlowParallel.shown?(state)

  @impl true
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         summary: nil,
         collab: nil,
         apis: nil,
         apis_for: nil,
         api_args: nil,
         statuses: [],
         pivot_statuses: nil,
         statuses_for: nil
       )}

  @impl true
  def update(%{refresh: true}, socket), do: {:ok, read_apis(socket)}

  def update(%{flow: flow} = assigns, socket) do
    socket =
      assign(socket,
        id: assigns.id,
        flow_id: assigns.flow_id,
        place: Map.get(assigns, :place, :sidebar),
        target: Map.get(assigns, :target)
      )

    if shown?(flow) do
      {:ok,
       socket
       |> assign(:summary, build(flow))
       |> assign(:collab, FlowState.collab(flow, socket.assigns.target, assigns.id <> "-editing"))
       |> put_statuses(flow)
       |> put_apis(flow, assigns.current_user)}
    else
      {:ok, assign(socket, summary: nil, collab: nil)}
    end
  end

  defp put_statuses(socket, flow) do
    around = Map.get(flow, :responses_around, [])
    proxy = Map.get(flow, :responses_proxy, [])
    read_for = {flow.drawn_from, around, proxy}

    if socket.assigns.statuses_for == read_for do
      socket
    else
      summary = ResponsesList.summary(flow.drawn_from, around, proxy, nil, flow.tenant_id)

      assign(socket,
        statuses_for: read_for,
        statuses: ResponsesList.statuses(summary),
        pivot_statuses: summary.own.pivot
      )
    end
  end

  # The saved pipeline's, as the settings panel's API section (`ApiSection`)
  # has them: not a new one's, a request's draft's or an earlier revision's.
  defp put_apis(socket, flow, user) do
    if socket.assigns.summary.api? do
      pipeline = flow.pipeline
      read_for = {pipeline.id, Map.get(pipeline, :updated_at)}
      socket = assign(socket, :api_args, {pipeline, flow.tenant_id, user})

      if socket.assigns.apis_for == read_for,
        do: socket,
        else: socket |> keep_apis(read_for) |> assign(:apis_for, read_for) |> read_apis()
    else
      assign(socket, apis: nil, apis_for: nil, api_args: nil)
    end
  end

  # The same pipeline saved again shows what it had until the new is read.
  defp keep_apis(%{assigns: %{apis_for: {id, _before}}} = socket, {id, _now}), do: socket
  defp keep_apis(socket, _read_for), do: assign(socket, :apis, nil)

  # A drift report for every definition on the pipeline's host, so a task
  # makes it (none before the page is connected) and the flow does not wait.
  # The last one asked for is the one whose answer counts (`start_async/3`).
  defp read_apis(%{assigns: %{api_args: {pipeline, tenant_id, user}, apis_for: of}} = socket),
    do: start_async(socket, :apis, fn -> {of, PipelineStatus.of(pipeline, tenant_id, user)} end)

  defp read_apis(socket), do: socket

  @impl true
  def handle_async(:apis, {:ok, {of, apis}}, %{assigns: %{apis_for: of}} = socket),
    do: {:noreply, assign(socket, :apis, apis)}

  # Of a pipeline, or a version of it, that is no longer the one shown.
  def handle_async(:apis, {:ok, _other}, socket), do: {:noreply, socket}

  def handle_async(:apis, {:exit, reason}, socket) do
    Logger.error("The API definitions of a flow's Summary were not read: #{inspect(reason)}")
    {:noreply, assign(socket, :apis, :error)}
  end

  # ---- What it says of the flow's state ------------------------------------

  @doc "What the Summary says of the flow, but for what is read apart (`update/2`)."
  @spec build(map()) :: map()
  def build(state) do
    pipeline = state.drawn_from
    private? = FlowState.private?(state)

    %{
      private?: private?,
      settings: settings(state, pipeline, private?),
      tenant_id: state.tenant_id,
      callers: if(private?, do: callers(state), else: []),
      wrappers: wrappers(state),
      calls: calls(state),
      triggers?: FlowTriggers.offered?(state),
      triggers: Enum.map(state.triggers, &trigger/1),
      api?:
        not private? and not FlowState.new?(state) and not FlowRequestDraft.draft?(state) and
          not FlowState.historical?(state)
    }
  end

  defp settings(state, pipeline, private?) do
    labels = (field(pipeline, :labels) || %{}) |> Enum.sort_by(&elem(&1, 0))

    %{
      # Beside the saved name the sidebar and the row above have.
      draft_name: draft_name(field(pipeline, :name), state.pipeline.name),
      enabled?: field(pipeline, :enabled) != false,
      # Priority orders matching; a private pipeline matches nothing.
      priority: if(not private?, do: field(pipeline, :priority)),
      deadline: field(pipeline, :deadline_ms),
      linked: FlowState.linked_exchange_id(state),
      labels: Enum.take(labels, 3),
      more_labels: max(length(labels) - 3, 0),
      parameters: declared(Declarations.names(field(pipeline, :parameters))),
      context: declared(ContextDeclarations.names(field(pipeline, :context))),
      changed: changed(state),
      shown?: settings_shown?(state),
      api_access:
        if(not private?, do: AccessTable.coverage(state.tenant_id, access_subject(pipeline)))
    }
  end

  defp draft_name(name, saved) when name in [nil, "", saved], do: nil
  defp draft_name(name, _saved), do: name

  defp settings_shown?(%{selected: %{kind: :pipeline}}), do: true
  defp settings_shown?(state), do: FlowState.pipeline_tab?(state)

  # What History's comparison changed in the settings.
  defp changed(%{details_tab: :history, history: %{diff: %{meta: [_ | _] = meta}}}),
    do: Enum.map_join(meta, ", ", &to_string/1)

  defp changed(_state), do: nil

  # The pipeline as `AccessTable.coverage/2` reads it: its host and path.
  defp access_subject(pipeline),
    do: %{host_pattern: field(pipeline, :host_pattern), conditions: field(pipeline, :conditions)}

  # A row of a draft may have no name yet, or one a second row repeats until
  # the save refuses it.
  defp declared(names), do: names |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()

  defp callers(state),
    do:
      for(
        caller <- state.callers,
        do: %{id: caller.id, name: caller.name, key: key(state, caller)}
      )

  # Each wrapper with the inner parameters it takes (what an Outer pipeline
  # parameter target here may write), and whether the canvas draws it.
  defp wrappers(state) do
    for %{pipeline: pipeline} <- state.wrappers do
      %{
        id: to_string(pipeline.id),
        name: pipeline.name,
        key: key(state, pipeline),
        takes: pipeline |> Nesting.inner_parameters() |> Declarations.names(),
        shown?: FlowState.wrapper_shown?(state, to_string(pipeline.id))
      }
    end
  end

  # One row per step of the pipeline itself that calls (a Script calling
  # several pipelines is one row each), in path order; not those a callee
  # calls in turn.
  defp calls(state) do
    for {call_key, frame} <- Enum.sort_by(state.calls, &elem(&1, 0)),
        owner = FlowGraph.callee_owner(call_key),
        match?({nil, _local}, FlowState.split_scope(owner)) do
      %{
        name: frame.pipeline.name,
        key: key(state, frame.pipeline),
        owner: owner,
        step: step_name(state.flow, owner),
        dom: String.replace(call_key, ~r/[^A-Za-z0-9_-]/, "-"),
        shown?: FlowState.call_open?(state, call_key)
      }
    end
  end

  defp step_name(flow, path) do
    Enum.find_value(FlowGraph.all_nodes(flow), path, fn node ->
      if Map.get(node, :path) == path, do: Map.get(node, :id) || path
    end)
  end

  # Another pipeline's flow, previewing the same exchange.
  defp key(state, pipeline),
    do:
      FlowComponents.workbench_key(
        to_string(pipeline.id),
        FlowState.link_exchange(state),
        state.details_tab
      )

  defp trigger(trigger),
    do: %{
      id: trigger.id,
      name: trigger.name,
      enabled: trigger.enabled,
      about: "#{TriggersTab.mode_label(trigger.mode)} · #{trigger.timing}"
    }

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  # ---- Drawing -------------------------------------------------------------

  @impl true
  def render(%{summary: nil} = assigns), do: ~H"<div id={@id} hidden></div>"

  def render(%{place: :rail} = assigns) do
    ~H"""
    <aside
      id={@id}
      class="alternera-summary-rail"
      aria-label="Summary"
      data-flow-summary
      data-palette-section="Summary"
    >
      <button
        type="button"
        id={"#{@id}-toggle"}
        class="alternera-summary-toggle"
        data-flow-summary-toggle
        aria-expanded="true"
        aria-controls={"#{@id}-panel"}
        title="Show or fold the Summary"
      >
        <.disclosure_chevron open size={:sm} spin={false} />
        <span>Summary</span>
      </button>
      <div id={"#{@id}-panel"} class="alternera-summary-panel">
        <.content {assigns} />
      </div>
    </aside>
    """
  end

  def render(assigns) do
    ~H"""
    <div>
      <.sidebar_summary id={@id}>
        <.content {assigns} />
      </.sidebar_summary>
    </div>
    """
  end

  # The settings open beside the canvas: a Summary laid over the page (the
  # folded sidebar's, a phone's drawer) closes, or it would cover them.
  defp open_settings(:rail, _id, target),
    do: JS.push("select_node", value: %{path: "pipeline"}, target: target)

  defp open_settings(:sidebar, id, target),
    do:
      JS.push(SidebarSummary.close(id), "select_node", value: %{path: "pipeline"}, target: target)

  defp content(assigns) do
    ~H"""
    <.settings_card
      id={@flow_id}
      settings={@summary.settings}
      private?={@summary.private?}
      collab={@collab}
      open={open_settings(@place, @id, @target)}
    />
    <.around flow_id={@flow_id} summary={@summary} target={@target} />
    <section :if={@summary.triggers?} id={"#{@id}-triggers"}>
      <h3 class="alternera-summary-heading">Triggers</h3>
      <p :if={@summary.triggers == []} class="alternera-summary-none">
        None: only traffic and calls run it.
      </p>
      <div :for={trigger <- @summary.triggers} id={"#{@id}-trigger-#{trigger.id}"}>
        <div class="flex items-center gap-2">
          <.item_link
            item={TriggerItem.key(@summary.tenant_id, trigger.id)}
            class="min-w-0 flex-1 truncate text-blue-600 hover:underline dark:text-blue-400"
            title={"Open the trigger #{trigger.name}"}
          >
            {trigger.name}
          </.item_link>
          <.alternera_badge color={if(trigger.enabled, do: "sky", else: "gray")} class="shrink-0">
            {if trigger.enabled, do: "On", else: "Off"}
          </.alternera_badge>
        </div>
        <span class="alternera-summary-none block truncate" title={trigger.about}>
          {trigger.about}
        </span>
      </div>
    </section>
    <section :if={@summary.api?} id={"#{@id}-api"}>
      <h3 class="alternera-summary-heading">API</h3>
      <p :if={not is_list(@apis) or @apis == []} class="alternera-summary-none">
        {no_apis(@apis)}
      </p>
      <div :for={entry <- if(is_list(@apis), do: @apis, else: [])} id={"#{@id}-api-#{entry.id}"}>
        <div class="flex items-baseline gap-2">
          <.item_link
            item={ApiDefinitionItem.key(@summary.tenant_id, entry.id)}
            class="min-w-0 truncate text-blue-600 hover:underline dark:text-blue-400"
            title={"Open the API definition #{entry.name}"}
          >
            {entry.name}
          </.item_link>
          <span class="alternera-summary-none shrink-0">{api_word(entry.state)}</span>
        </div>
        <span
          :for={operation <- entry.operations}
          class="block truncate font-mono text-gray-700 dark:text-gray-200"
          title={operation.key}
        >
          {operation.key}
        </span>
      </div>
    </section>
    <section :if={@statuses != [] or @pivot_statuses != nil} id={"#{@id}-responses"}>
      <h3 class="alternera-summary-heading">Possible responses</h3>
      <div class="flex flex-wrap items-center gap-1">
        <span
          :for={status <- @statuses}
          class="alternera-pill alternera-pill-gray font-mono"
        >
          {status}
        </span>
        <span :if={@pivot_statuses == :upstream} class="alternera-summary-none">
          and the upstream's
        </span>
        <span :if={@pivot_statuses == :continue} class="alternera-summary-none">
          and the inner pipelines'
        </span>
      </div>
    </section>
    """
  end

  defp no_apis(nil), do: "Reading the API definitions…"
  defp no_apis(:error), do: "The API definitions could not be read."
  defp no_apis([]), do: "No API definition covers this host and path."

  defp api_word(:implements), do: nil
  defp api_word(:wraps), do: "wrapped"
  defp api_word(_other), do: "not in it"

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :settings, :map, required: true
  attr :private?, :boolean, required: true
  attr :collab, :map, default: nil
  attr :open, :any, required: true

  defp settings_card(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id}-node-pipeline"}
      phx-click={@open}
      data-flow-opens-details={@id}
      data-sidebar-close
      class={["alternera-summary-card", EditingPresence.node_accent(@collab, "meta")]}
      aria-current={@settings.shown? && "true"}
      title="Open the pipeline's own settings"
    >
      <EditingPresence.node_badges
        id={"#{@id}-node-pipeline-editing"}
        node="meta"
        collab={@collab}
      />
      <span class="flex w-full items-center gap-2">
        <span class="flex-1 text-sm font-semibold text-gray-900 dark:text-white">Settings</span>
        <.alternera_badge :if={@private?} color="indigo">Private</.alternera_badge>
        <span
          id={"#{@id}-pipeline-enabled-state"}
          class={[
            "alternera-pill",
            if(@settings.enabled?, do: "alternera-pill-sky", else: "alternera-pill-gray")
          ]}
        >
          {if @settings.enabled?, do: "Enabled", else: "Disabled"}
        </span>
      </span>
      <span
        :if={@settings.draft_name}
        id={"#{@id}-pipeline-draft-name"}
        class="block max-w-full truncate font-medium text-gray-900 dark:text-white"
        title={@settings.draft_name}
      >
        {@settings.draft_name}
      </span>
      <FlowHistoryPanel.diff_badge
        :if={@settings.changed}
        mark={:changed}
        id={"#{@id}-node-pipeline-diff"}
        title={"Changed: " <> @settings.changed}
      />
      <span
        :if={@settings.priority || @settings.deadline}
        class="flex flex-wrap items-center gap-x-3 gap-y-1"
      >
        <span :if={@settings.priority}>
          <span class="alternera-summary-none">Priority</span> {@settings.priority}
        </span>
        <span :if={@settings.deadline}>
          <span class="alternera-summary-none">Deadline</span> {@settings.deadline} ms
        </span>
      </span>
      <.api_shield
        :if={@settings.api_access}
        id={"#{@id}-pipeline-api-shield"}
        coverage={@settings.api_access}
      />
      <span id={"#{@id}-pipeline-linked"} class="block" title={@settings.linked}>
        <span class="alternera-summary-none">Connected exchange</span>
        <span class="font-mono">
          {if @settings.linked, do: String.slice(@settings.linked, 0, 8), else: "none"}
        </span>
      </span>
      <span :if={@settings.labels != []} class="flex max-w-full flex-wrap gap-1">
        <span
          :for={{key, value} <- @settings.labels}
          class="alternera-pill alternera-pill-gray max-w-full truncate font-mono"
        >
          {key}{if value not in [nil, ""], do: "=" <> to_string(value)}
        </span>
        <span :if={@settings.more_labels > 0} class="alternera-summary-none">
          +{@settings.more_labels}
        </span>
      </span>
      <.declared_row
        id={"#{@id}-pipeline-card-parameters"}
        label="Parameters"
        names={@settings.parameters}
      />
      <.declared_row
        id={"#{@id}-pipeline-card-context"}
        label="Context"
        names={@settings.context}
      />
    </button>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :names, :list, required: true

  # The names declared; no row when nothing is.
  defp declared_row(assigns) do
    assigns = assign(assigns, shown: Enum.take(assigns.names, 3), more: length(assigns.names) - 3)

    ~H"""
    <span
      :if={@names != []}
      id={@id}
      class="flex max-w-full flex-wrap items-center gap-1"
      title={Enum.join(@names, ", ")}
    >
      <span class="alternera-summary-none">{@label}</span>
      <span
        :for={name <- @shown}
        id={"#{@id}-#{name}"}
        class="alternera-pill alternera-pill-gray alternera-flow-name-pill font-mono"
      >
        {name}
      </span>
      <span :if={@more > 0} id={"#{@id}-more"} class="alternera-summary-none">+{@more}</span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :coverage, :any, required: true

  # The mark for an API that checks access ahead of the pipeline
  # (`AccessFields.api_note/1` says the same in the settings): a sky shield
  # when the API decides every request the pipeline takes, a grey one when its
  # own block still decides some (an open operation, a change not released
  # yet, or a pipeline the API covers in part); the API named in words either
  # way.
  defp api_shield(%{coverage: {kind, entry}} = assigns) do
    whole? = AccessFields.covered_whole?(assigns.coverage)

    {state, title} =
      cond do
        whole? ->
          {"all", "Covered by the API #{entry.name}: it decides who may run this pipeline"}

        kind == :all and not Map.get(entry, :live?, true) ->
          {"pending",
           "Covered by the API #{entry.name} once the releases in force hold its access; until then " <>
             "this pipeline's own block decides"}

        kind == :all ->
          {"open",
           "Covered by the API #{entry.name}, which checks every request first; its open " <>
             "operations still meet this pipeline's own block"}

        true ->
          {"some",
           "Partly covered by the API #{entry.name}: it decides some of the requests this " <>
             "pipeline takes; its own block decides the rest"}
      end

    assigns =
      assign(assigns,
        name: entry.name,
        whole?: whole?,
        state: state,
        title: title,
        suffix: if(kind == :some, do: " (partly)", else: "")
      )

    ~H"""
    <span
      id={@id}
      data-api-shield={@state}
      title={@title}
      class={[
        "inline-flex max-w-full items-center gap-1",
        if(@whole?,
          do: "text-sky-700 dark:text-sky-300",
          else: "text-gray-600 dark:text-gray-300"
        )
      ]}
    >
      <.icon name="hero-shield-check" class="h-3.5 w-3.5 shrink-0" />
      <span class="min-w-0 truncate">
        <span class="sr-only">{@title}.</span>
        <span aria-hidden="true">API {@name}{@suffix}</span>
      </span>
    </span>
    """
  end

  attr :flow_id, :string, required: true
  attr :summary, :map, required: true
  attr :target, :any, default: nil

  # The pipelines around this one, each a link to its flow, previewing the
  # same exchange, and a button that draws it on the canvas.
  defp around(assigns) do
    ~H"""
    <section :if={@summary.private?} id={"#{@flow_id}-called-by"}>
      <h3 class="alternera-summary-heading">Called by</h3>
      <p :if={@summary.callers == []} class="alternera-summary-none">
        no pipeline: a Call step or a Script's pipeline.call names it by id or name
      </p>
      <ClampBox.clamp_box
        :if={@summary.callers != []}
        id={"#{@flow_id}-called-by-rows"}
        label="Called by"
      >
        <.item_link
          :for={caller <- @summary.callers}
          id={"#{@flow_id}-called-by-#{caller.id}"}
          item={caller.key}
          class="block truncate text-blue-600 hover:underline dark:text-blue-400"
          title={caller.name}
        >
          ↳ {caller.name}
        </.item_link>
      </ClampBox.clamp_box>
    </section>
    <section :if={@summary.wrappers != []} id={"#{@flow_id}-wrapped-by"}>
      <h3 class="alternera-summary-heading">Wrapped by</h3>
      <ClampBox.clamp_box id={"#{@flow_id}-wrapped-by-rows"} label="Wrapped by">
        <div
          :for={wrapper <- @summary.wrappers}
          id={"#{@flow_id}-wrapped-by-#{wrapper.id}"}
          data-palette-scope={wrapper.name}
        >
          <.item_link
            item={wrapper.key}
            class="block truncate text-blue-600 hover:underline dark:text-blue-400"
            title={wrapper.name}
          >
            ↰ {wrapper.name}
          </.item_link>
          <span
            :if={wrapper.takes != []}
            class="alternera-summary-none block truncate"
            title={Enum.join(wrapper.takes, ", ")}
          >
            takes <span class="font-mono">{Enum.join(wrapper.takes, ", ")}</span>
          </span>
          <span :if={wrapper.shown?} class="alternera-summary-none block">on the canvas</span>
          <button
            :if={not wrapper.shown?}
            type="button"
            id={"#{@flow_id}-wrapped-by-#{wrapper.id}-show"}
            phx-click="show_wrapper"
            phx-value-id={wrapper.id}
            phx-target={@target}
            title="Draw this pipeline around the flow (its name opens its own flow)"
            class="alternera-btn alternera-btn-secondary alternera-btn-xs my-1"
          >
            Show around
          </button>
        </div>
      </ClampBox.clamp_box>
    </section>
    <section :if={@summary.calls != []} id={"#{@flow_id}-calls-box"}>
      <h3 class="alternera-summary-heading">Calls</h3>
      <ClampBox.clamp_box id={"#{@flow_id}-calls-box-rows"} label="Calls">
        <div :for={call <- @summary.calls} id={"#{@flow_id}-calls-box-#{call.dom}"}>
          <.item_link
            item={call.key}
            class="block truncate text-blue-600 hover:underline dark:text-blue-400"
            title={"#{call.name}, called from step #{call.step}"}
          >
            ↳ {call.name}
          </.item_link>
          <span :if={call.shown?} class="alternera-summary-none block">on the canvas</span>
          <button
            :if={not call.shown?}
            type="button"
            id={"#{@flow_id}-calls-box-#{call.dom}-show"}
            phx-click="toggle_call"
            phx-value-path={call.owner}
            phx-target={@target}
            title="Draw this pipeline inline, inside the step that calls it"
            class="alternera-btn alternera-btn-secondary alternera-btn-xs my-1"
          >
            Show inline
          </button>
        </div>
      </ClampBox.clamp_box>
    </section>
    """
  end
end
