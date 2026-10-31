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
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]

  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxyWeb.Components.ConditionEditor
  alias AlterneraProxyWeb.Components.EnabledSwitch
  alias AlterneraProxyWeb.Components.HostPatternField
  alias AlterneraProxyWeb.Components.ProxyUserCondition
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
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
          )
      )

    ~H"""
    <aside id={"#{@id}-details"} class="alternera-flow-details" aria-label="Match conditions">
      <%!-- What an agent changed here: its pill on the canvas says so. --%>
      <div :if={@collab} class="px-3 pb-2">
        <EditingPresence.node_mark_panel id={"#{@id}-mark-panel"} node="match" collab={@collab} />
      </div>
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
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
            <span
              id={"#{@id}-match-time"}
              class="text-xs tabular-nums text-gray-500 dark:text-gray-400"
              title="Time to match the request: the host, then every condition"
            >
              {@match.us} µs
            </span>
          </div>
          <ul class="space-y-0.5 text-xs text-gray-700 dark:text-gray-300">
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
