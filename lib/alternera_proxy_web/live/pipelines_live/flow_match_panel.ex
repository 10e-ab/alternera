defmodule AlterneraProxyWeb.PipelinesLive.FlowMatchPanel do
  @moduledoc """
  The pipeline's match in the flow's details (`FlowComponents`), opened by
  the Match box on the canvas: the host pattern and the conditions a
  request must meet for the pipeline to take it, the editor's Match
  Conditions. Outside edit mode it lists them; in edit mode
  (`FlowEditing`) the host is the editor's host field (`HostPatternField`:
  Any host, stored as `*`, or Specific hosts; `set_host_mode`,
  `flow_set_host`) and the conditions
  are the editor's own condition rows and picker (`ConditionEditor`),
  named by their editing ids in the draft (`FlowState`'s
  `draft.conditions`), each change an operation on the draft.

  A private pipeline's box on the canvas is its Parameters, so for one the
  panel is headed Parameters and lists them above the match: each declared
  parameter with its type, default, description and the value the call
  passed on the previewed exchange, and in edit mode the editor's
  parameters panel (`Editor.Panels.parameters_panel/1`), as the Pipeline
  panel has it.
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxyWeb.Components.ConditionEditor
  alias AlterneraProxyWeb.Components.EnabledSwitch
  alias AlterneraProxyWeb.Components.HostPatternField
  alias AlterneraProxyWeb.Components.ProxyUserCondition
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.Editor.Panels
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.FlowPipelinePanel
  alias AlterneraProxyWeb.PipelinesLive.FlowState

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true
  attr :collab, :map, default: nil, doc: "what the canvas's marks read"

  def panel(assigns) do
    flow = assigns.flow
    host = Map.get(flow.drawn_from, :host_pattern) || Map.get(flow.drawn_from, "host_pattern")
    editing? = flow.editing? and flow.draft != nil

    assigns =
      assign(assigns,
        host: host,
        # A private pipeline (`Pipelines.Private`) keeps its host.
        private?: Private.private?(flow.drawn_from),
        editing?: editing?,
        can_edit?: FlowEditing.can_edit?(flow),
        match: FlowState.dry_match(flow),
        stored:
          List.wrap(
            Map.get(flow.drawn_from, :conditions) || Map.get(flow.drawn_from, "conditions")
          ),
        conditions:
          if(editing?,
            do: Map.new(flow.draft.conditions, &{&1["_eid"], &1}),
            else: %{}
          ),
        proxy_users:
          if(editing?,
            do: ProxyUserCondition.options(flow.tenant_id, assigns.current_user),
            else: []
          ),
        # A private pipeline's box on the canvas is its Parameters: the
        # panel lists them first, the editor's parameters panel in edit
        # mode (the Pipeline panel's, `FlowPipelinePanel`), and the match
        # under them.
        params: FlowComponents.call_params(flow),
        parameter_rows:
          if(editing?, do: FlowEditing.current_rows(flow.drawn_from, :parameters), else: [])
      )

    ~H"""
    <aside
      id={"#{@id}-details"}
      class="alternera-flow-details"
      aria-label={if(@params, do: "Parameters and match", else: "Match conditions")}
    >
      <%!-- What an agent changed here: its pill on the canvas says so. --%>
      <div :if={@collab} class="px-3 pb-2">
        <EditingPresence.node_mark_panel id={"#{@id}-mark-panel"} node="match" collab={@collab} />
      </div>
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div :if={@params} class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Parameters</h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            What a Call step or a script's <code class="font-mono">pipeline.call</code>
            passes this pipeline, read as <code class="font-mono">input.&lt;name&gt;</code>.
            <span :if={@can_edit? and not @editing?}>Change them on Configuration.</span>
          </p>
        </div>
        <div :if={!@params} class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Match</h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            The requests this pipeline takes: its host, and every condition.
            <span :if={@can_edit? and not @editing?}>Change them on Configuration.</span>
          </p>
        </div>
        <.help_link topic={:pipeline_flow} />
        <button
          type="button"
          id={"#{@id}-details-close"}
          phx-click="close_node"
          phx-target={@target}
          class="alternera-icon-btn shrink-0"
          aria-label="Close the match"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 py-3 text-sm">
        <%= if @params && @editing? do %>
          <%!-- A form, as the panel's fields send their own changes. --%>
          <form id={"#{@id}-match-params"} phx-submit="flow_noop" phx-target={@target}>
            <Panels.parameters_panel
              parameters={@parameter_rows}
              continue?={Flow.pivot_kind(@flow.drawn_from) == :continue}
              undeclared={FlowPipelinePanel.undeclared_reads(@flow.drawn_from, @parameter_rows)}
              errors={[]}
              read_only={false}
              collab={nil}
              myself={@target}
              dom_prefix={"#{@id}-"}
              headed={false}
            />
          </form>
          <section
            :if={Enum.any?(@params.declared, & &1.passed)}
            id={"#{@id}-match-params-passed"}
            class="space-y-1"
          >
            <h3 class="alternera-flow-details-heading">Passed on this exchange</h3>
            <.alternera_detail_list layout="rows" size="xs">
              <:item :for={param <- @params.declared} :if={param.passed} label={param.name}>
                <code class="font-mono break-all">{param.passed}</code>
                <.passed_from from={param.passed_from} />
              </:item>
            </.alternera_detail_list>
          </section>
        <% end %>
        <.declared_params :if={@params && !@editing?} id={@id} params={@params} />
        <h3
          :if={@params}
          id={"#{@id}-match-heading"}
          class="alternera-flow-details-heading border-t border-gray-200 pt-3 dark:border-gray-700"
        >
          Match
        </h3>
        <%= if @editing? do %>
          <form
            id={"#{@id}-match-host"}
            phx-change="flow_set_host"
            phx-submit="flow_noop"
            phx-target={@target}
          >
            <HostPatternField.field
              id_prefix={"#{@id}-match-host"}
              input_id={"#{@id}-match-host-input"}
              name="host_pattern"
              value={@host}
              any_host={HostPatternField.any_host_pattern?(@host)}
              any_value="*"
              target={@target}
              label="Host"
              group_label="Hosts this pipeline matches"
              required={false}
              debounce="400"
            />
          </form>
          <div class="flex items-center gap-2">
            <EnabledSwitch.switch_button
              id={"#{@id}-match-private"}
              checked={@private?}
              aria-label="Private"
              phx-click="flow_toggle_private"
              phx-target={@target}
            />
            <span class="text-sm text-gray-700 dark:text-gray-300">Private</span>
          </div>
          <p
            :if={@private?}
            id={"#{@id}-match-host-private"}
            class="text-xs text-gray-500 dark:text-gray-400"
          >
            Private: matches no request, runs only when another pipeline's Call step calls it.
          </p>
          <%!-- A form, as LiveView sends a change only from one; each
               control names its own event. Enter submits nothing. --%>
          <form
            id={"#{@id}-match-conditions"}
            phx-change="update_condition_field"
            phx-target={@target}
            phx-submit="flow_noop"
          >
            <div class="mb-2 flex items-center justify-between gap-2">
              <h3 class="alternera-flow-details-heading mb-0">Conditions</h3>
              <ConditionEditor.picker
                id={"#{@id}-match-add-condition"}
                types={ConditionEditor.match_types()}
                target={@target}
                hook="ResetPicker"
                aria_label="Add a match condition"
              />
            </div>
            <p :if={@conditions == %{}} class="text-xs text-gray-500 dark:text-gray-400">
              None: every request to the host matches.
            </p>
            <ConditionEditor.rows
              id_prefix={"#{@id}-match-condition-"}
              conditions={@conditions}
              target={@target}
              proxy_user_options={@proxy_users}
              numbered_labels
            />
          </form>
        <% else %>
          <.alternera_detail_list layout="rows" size="xs">
            <:item label="Host">{HostPatternField.display(@host)}</:item>
          </.alternera_detail_list>
          <p
            :if={@private?}
            id={"#{@id}-match-host-private"}
            class="text-xs text-gray-500 dark:text-gray-400"
          >
            Private: matches no request, runs only when another pipeline's Call step calls it.
          </p>
          <section id={"#{@id}-match-conditions"}>
            <h3 class="alternera-flow-details-heading">Conditions</h3>
            <p :if={@stored == []} class="text-xs text-gray-500 dark:text-gray-400">
              None: every request to the host matches.
            </p>
            <ul class="space-y-1">
              <li
                :for={condition <- @stored}
                class="rounded bg-gray-50 px-2 py-1 font-mono text-xs text-gray-800 dark:bg-gray-900/60 dark:text-gray-200"
              >
                {FlowGraph.conditions_text([condition], :infinity)}
              </li>
            </ul>
          </section>
        <% end %>
        <section
          :if={@match}
          id={"#{@id}-match-live"}
          class="space-y-2 border-t border-gray-200 pt-3 dark:border-gray-700"
        >
          <div class="flex items-center gap-2">
            <h3 class="alternera-flow-details-heading mb-0 flex-1">On this exchange</h3>
            <FlowComponents.match_pill matched?={@match.matched?} />
            <.duration_text
              :if={@match.us}
              id={"#{@id}-match-time"}
              us={@match.us}
              label={
                Map.get(@match, :us_label) ||
                  "Time to match the request: the host, then every condition"
              }
              class="text-xs tabular-nums text-gray-500 dark:text-gray-400"
            />
          </div>
          <%!-- As recorded (`FlowState.dry_match/1`): an execution keeps
               that the request matched, not how each condition held. --%>
          <p
            :if={Map.get(@match, :recorded?, false)}
            id={"#{@id}-match-recorded"}
            class="text-xs text-gray-500 dark:text-gray-400"
          >
            As recorded: the execution keeps that the request matched, not each condition's result.
            Preview it to see them.
          </p>
          <ul
            :if={not Map.get(@match, :recorded?, false)}
            class="space-y-0.5 text-xs text-gray-700 dark:text-gray-300"
          >
            <li id={"#{@id}-match-live-host"} data-holds={to_string(@match.host?)} class="flex gap-1">
              <.holds holds?={@match.host?} />
              <span>host pattern <code class="font-mono">{HostPatternField.display(@host)}</code></span>
            </li>
            <li
              :for={{entry, index} <- Enum.with_index(@match.conditions)}
              id={"#{@id}-match-live-condition-#{index}"}
              data-holds={to_string(entry.holds?)}
              class="flex gap-1"
            >
              <.holds holds?={entry.holds?} />
              <span class="font-mono break-all">{FlowGraph.conditions_text(
                [entry.condition],
                :infinity
              )}</span>
            </li>
          </ul>
        </section>
      </div>
    </aside>
    """
  end

  # A private pipeline's declared parameters outside edit mode, one box
  # each as the editor draws them: the name, its type and whether it is
  # required, the default, the description, and what the caller passed on
  # the previewed exchange (`FlowComponents.call_params/1`).
  attr :id, :string, required: true
  attr :params, :map, required: true

  defp declared_params(assigns) do
    ~H"""
    <section id={"#{@id}-match-params"} class="space-y-2">
      <p
        :if={@params.declared == []}
        id={"#{@id}-match-params-none"}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        None declared: a call passes any input.
      </p>
      <div
        :for={param <- @params.declared}
        id={"#{@id}-match-param-#{param.name}"}
        class="alternera-field-group space-y-1 text-xs"
      >
        <div class="flex flex-wrap items-center gap-1.5">
          <span class="font-mono font-medium text-gray-900 dark:text-gray-100">{param.name}</span>
          <span class="text-gray-500 dark:text-gray-400">{param.type}</span>
          <.alternera_badge :if={param.required?} color="blue">required</.alternera_badge>
        </div>
        <p :if={param.description} class="text-gray-600 dark:text-gray-300">{param.description}</p>
        <.alternera_detail_list layout="rows" size="xs">
          <:item :if={param.default} label="Default">
            <code class="font-mono break-all">{param.default}</code>
          </:item>
          <:item :if={param.passed} label="On this exchange">
            <code id={"#{@id}-match-param-#{param.name}-passed"} class="font-mono break-all">
              {param.passed}
            </code>
            <.passed_from from={param.passed_from} />
          </:item>
        </.alternera_detail_list>
      </div>
    </section>
    """
  end

  # Where the value the preview's call passes comes from: typed in the
  # Inputs, recorded on the exchange, or the parameter's default.
  attr :from, :atom, default: nil

  defp passed_from(assigns) do
    ~H"""
    <span :if={@from} class="ml-1 text-gray-500 dark:text-gray-400">
      ({passed_from_text(@from)})
    </span>
    """
  end

  defp passed_from_text(:edited), do: "edited"
  defp passed_from_text(:recorded), do: "recorded"
  defp passed_from_text(:default), do: "default"

  # Whether a part of the match held, marked as the Preview panel's Match
  # section marks it.
  attr :holds?, :boolean, required: true

  defp holds(assigns) do
    ~H"""
    <.icon
      name={if(@holds?, do: "hero-check-circle", else: "hero-x-circle")}
      class={[
        "w-4 h-4 flex-shrink-0",
        if(@holds?, do: "text-green-600 dark:text-green-400", else: "text-red-600 dark:text-red-400")
      ]}
    />
    <span class="sr-only">{if @holds?, do: "holds", else: "fails"}</span>
    """
  end
end
