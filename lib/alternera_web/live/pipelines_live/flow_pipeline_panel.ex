defmodule AlterneraWeb.PipelinesLive.FlowPipelinePanel do
  @moduledoc """
  The pipeline's own settings in the flow's details (`FlowComponents`),
  opened by the Pipeline card above the canvas: what the editor's Details column
  holds. Drawn from what the flow draws (`FlowState`'s `drawn_from`: the
  draft while there is one, else the saved pipeline).

  Outside edit mode it lists the settings. In edit mode (`FlowEditing`)
  the pipeline's fields are a form whose every change is a `set_meta`
  operation on the draft (`flow_set_meta`), the labels can be added,
  changed and removed, and the declared parameters and context are the
  editor's own panels (`Editor.Panels`), each change sent to the draft
  whole (`FlowEditing.change_rows/4`). The match is listed, with a link
  to the Match box, where it is edited. The access block
  (`Editor.AccessFields`) is a form of its own, each change a `set_meta`
  as well.

  On top, the **Connected exchange**, as the editor's Details column has it:
  the exchange the pipeline links (the draft's), with Copy and Show (a
  Workbench tab); in edit mode a pasted id and **Update**, **Connect last
  match**, **Clear**, and **Connect it** for the exchange the flow was opened
  with (`FlowEditing.link_exchange/3`). The Preview's Connected exchange
  follows.

  At the end, after the settings, the sections the editor's Details column
  ends with too (`PipelineSideSections`): the **Triggers** that run the
  pipeline (`FlowTriggers`, with Schedule and Source to add one), its
  **API** section (`ApiSection`, a saved, non-private pipeline outside
  Parallel and Text, where the Details column draws it) and its
  **Possible responses** (`ResponsesList`, a step a response names picked
  on the canvas on a click).
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.EnabledSwitch, only: [enabled_switch: 1]
  import AlterneraWeb.Components.HelpLink, only: [help_link: 1]

  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.ContextDeclarations
  alias Alternera.Pipelines.ContextRefs
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.PathLabel
  alias AlterneraWeb.Components.HostPatternField
  alias AlterneraWeb.PipelinesLive.ApiSection
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.PipelinesLive.Editor.Panels
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTriggers
  alias AlterneraWeb.PipelinesLive.PipelineSideSections

  @over_limit [
    {"Refuse — fail the body step", "refuse"},
    {"Bypass — send the body on unchanged", "bypass"},
    {"Warn — run the steps anyway and notify", "warn"}
  ]

  # When a body's JSON index is built (`Runner.json_index/2`).
  @body_index [
    {"Auto — built when a step needs it for a JSON path", "auto"},
    {"Always — built before the first body step", "always"},
    {"Off — each JSON path read scans the body again", "off"}
  ]

  @log_levels [
    {"Off", "off"},
    {"Debug (default)", "debug"},
    {"Info", "info"},
    {"Warning", "warning"},
    {"Error", "error"}
  ]

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true
  attr :collab, :map, default: nil, doc: "what the canvas's marks read"
  attr :responses, :map, default: nil, doc: "the possible responses (`ResponsesList`)"
  attr :raises_source_attrs, :any, default: nil, doc: "picks a step a response names"
  attr :api?, :boolean, default: false, doc: "whether the API section is shown"

  def panel(assigns) do
    pipeline = assigns.flow.drawn_from

    values =
      Map.new(
        ~w(name description priority enabled deadline_ms body_max_bytes over_limit failure_log_level
           request_body_index response_body_index),
        &{&1, field(pipeline, &1)}
      )

    assigns =
      assign(assigns,
        values: values,
        form:
          to_form(stringify(values),
            as: :pipeline,
            id: "#{assigns.id}-pipeline",
            errors: name_errors(assigns.flow)
          ),
        labels: (field(pipeline, "labels") || %{}) |> Enum.sort_by(&elem(&1, 0)),
        conditions: List.wrap(field(pipeline, "conditions")),
        host_pattern: field(pipeline, "host_pattern"),
        parameters: names(field(pipeline, "parameters")),
        context: names(field(pipeline, "context")),
        parameter_rows: FlowEditing.current_rows(pipeline, :parameters),
        context_rows: FlowEditing.current_rows(pipeline, :context),
        editing?: assigns.flow.editing?,
        can_edit?: FlowEditing.can_edit?(assigns.flow),
        access_groups: List.wrap(field(pipeline, "access_groups")),
        access_clients: List.wrap(field(pipeline, "access_clients")),
        access_scopes: List.wrap(field(pipeline, "access_scopes")),
        # A new pipeline without a path label is offered its path
        # condition's pattern (`PathLabel`), as in the editor; nothing is
        # added unasked.
        suggested_path:
          (assigns.flow.editing? and FlowState.new?(assigns.flow)) &&
            PathLabel.suggest(List.wrap(field(pipeline, "conditions")), field(pipeline, "labels"))
      )

    access_blocks =
      AccessFields.blocks(
        %{
          access_groups: assigns.access_groups,
          access_clients: assigns.access_clients,
          access_scopes: assigns.access_scopes
        },
        assigns.flow.wrappers
      )

    assigns =
      assign(assigns,
        access_blocks: access_blocks,
        # For the fields, and for the names of a block's clients: read once,
        # when the flow state is built (`FlowState.build/3`), not per render.
        access_roster:
          Map.get(assigns.flow, :access_roster) || %{users: [], groups: [], complete?: false},
        # An API that checks access and covers the pipeline (an ETS read).
        api_coverage:
          AccessTable.coverage(Map.get(assigns.flow, :tenant_id), %{
            host_pattern: assigns.host_pattern,
            conditions: assigns.conditions
          })
      )

    ~H"""
    <aside id={"#{@id}-details"} class="alternera-flow-details" aria-label="Pipeline settings">
      <%!-- What an agent changed here: its pill on the canvas says so. --%>
      <div :if={@collab} class="px-3 pb-2">
        <EditingPresence.node_mark_panel id={"#{@id}-mark-panel"} node="meta" collab={@collab} />
      </div>
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Pipeline</h2>
          <p class="truncate text-xs text-gray-500 dark:text-gray-400">
            <%= cond do %>
              <% @editing? -> %>
                Changes go into the draft.
              <% @can_edit? -> %>
                Its own settings. Change them on Configuration.
              <% true -> %>
                Its own settings.
            <% end %>
          </p>
        </div>
        <.help_link topic={:pipeline_flow} />
        <button
          type="button"
          id={"#{@id}-details-close"}
          phx-click="close_node"
          phx-target={@target}
          class="alternera-icon-btn shrink-0"
          aria-label="Close the pipeline's settings"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 py-3 text-sm">
        <.live_component
          :if={not FlowState.new?(@flow)}
          module={AlterneraWeb.PipelinesLive.ActivityLinks}
          id={"#{@id}-pipeline-activity"}
          id_prefix={"#{@id}-pipeline-activity"}
          pipeline_id={@flow.pipeline.id}
          source_exchange_id={FlowState.linked_exchange_id(@flow)}
          copy_at={
            if FlowState.linked_exchange_id(@flow) == Map.get(@flow.pipeline, :source_exchange_id),
              do: Map.get(@flow.pipeline, :linked_exchange_snapshot_at)
          }
          tenant_id={@flow.tenant_id}
          current_user={@current_user}
          editor_last_match={@flow.last_match}
          refresh_target={@target || "##{@id}"}
        />
        <.linked_exchange id={@id} flow={@flow} target={@target} editing?={@editing?} />
        <%= if @editing? do %>
          <%!-- Keyed by `edit_gen`: Save and Discard draw the fields anew,
               or a focused one would keep the text the draft dropped. --%>
          <div id={"#{@id}-pipeline-fields-#{@flow.edit_gen}"}>
            <.form
              for={@form}
              id={"#{@id}-pipeline-form"}
              phx-change="flow_set_meta"
              phx-submit="flow_set_meta"
              phx-target={@target}
              class="space-y-3"
            >
              <.input field={@form[:name]} type="text" label="Name" phx-debounce="400" />
              <.input
                field={@form[:description]}
                type="textarea"
                label="Description"
                rows="3"
                phx-debounce="400"
              />
              <div>
                <.enabled_switch
                  id={"#{@id}-pipeline-enabled"}
                  name="pipeline[enabled]"
                  checked={@values["enabled"] != false}
                />
              </div>
              <div class="grid grid-cols-2 gap-3">
                <.input
                  field={@form[:priority]}
                  type="number"
                  label="Priority"
                  control_size="sm"
                  phx-debounce="400"
                />
                <.input
                  field={@form[:deadline_ms]}
                  type="number"
                  label="Deadline (ms)"
                  placeholder="10000"
                  min="1"
                  max="600000"
                  control_size="sm"
                  phx-debounce="400"
                />
              </div>
              <.input
                field={@form[:body_max_bytes]}
                type="number"
                label="Body limit (bytes)"
                placeholder="The tenant's"
                min="1"
                control_size="sm"
                phx-debounce="400"
              />
              <.input
                field={@form[:over_limit]}
                type="select"
                label="Over the limit"
                options={over_limit_options()}
                value={@values["over_limit"] || "refuse"}
                control_size="sm"
              />
              <.input
                field={@form[:failure_log_level]}
                type="select"
                label="Log failures"
                options={log_level_options()}
                value={@values["failure_log_level"] || "debug"}
                control_size="sm"
              />
              <.input
                :for={
                  {key, label} <- [
                    {:request_body_index, "Request body index"},
                    {:response_body_index, "Response body index"}
                  ]
                }
                field={@form[key]}
                type="select"
                label={label}
                options={body_index_options()}
                value={@values[Atom.to_string(key)] || "auto"}
                control_size="sm"
              />
            </.form>
          </div>
        <% else %>
          <.alternera_detail_list layout="rows" size="xs">
            <:item label="Name">{@values["name"]}</:item>
            <:item :if={@values["description"]} label="Description">
              <span class="whitespace-pre-line">{@values["description"]}</span>
            </:item>
            <:item label="Enabled">{if @values["enabled"] == false, do: "No", else: "Yes"}</:item>
            <:item label="Priority">{@values["priority"]}</:item>
            <:item label="Deadline">{ms(@values["deadline_ms"])}</:item>
            <:item label="Body limit">{bytes(@values["body_max_bytes"])}</:item>
            <:item label="Over the limit">
              {label(@values["over_limit"] || "refuse", over_limit_options())}
            </:item>
            <:item label="Log failures">
              {label(@values["failure_log_level"] || "debug", log_level_options())}
            </:item>
            <:item label="Request body index">
              {label(@values["request_body_index"] || "auto", body_index_options())}
            </:item>
            <:item label="Response body index">
              {label(@values["response_body_index"] || "auto", body_index_options())}
            </:item>
          </.alternera_detail_list>
        <% end %>

        <%!-- Who may run the pipeline once it is picked: its own form, as
             each change is a `set_meta` (`AccessFields`). --%>
        <%= if @editing? do %>
          <%!-- Keyed by `edit_gen`, as the settings form above. --%>
          <div id={"#{@id}-pipeline-access-fields-#{@flow.edit_gen}"}>
            <.form
              for={%{}}
              as={:pipeline}
              id={"#{@id}-pipeline-access-form"}
              phx-change="flow_set_meta"
              phx-submit="flow_set_meta"
              phx-target={@target}
            >
              <AccessFields.fields
                dom_prefix={"#{@id}-"}
                api_coverage={@api_coverage}
                tenant_id={@flow.tenant_id}
                groups={@access_groups}
                clients={@access_clients}
                scopes={@access_scopes}
                roster={@access_roster}
                target={@target}
                variant="flow"
                live={@flow.access_live}
                wrappers={@flow.wrappers}
              />
            </.form>
          </div>
        <% else %>
          <section id={"#{@id}-pipeline-access"}>
            <h3 class="alternera-flow-details-heading">Access</h3>
            <AccessFields.api_note
              id={"#{@id}-pipeline-access-api"}
              coverage={@api_coverage}
              tenant_id={@flow.tenant_id}
            />
            <AccessFields.live_note
              :if={not AccessFields.covered_whole?(@api_coverage)}
              id={"#{@id}-pipeline-access-live"}
              live={@flow.access_live}
              roster={@access_roster}
            />
            <AccessFields.summary
              :if={not AccessFields.covered_whole?(@api_coverage)}
              id={"#{@id}-pipeline-access-summary"}
              blocks={@access_blocks}
              roster={@access_roster}
            />
            <.alternera_detail_list
              :if={
                not AccessFields.covered_whole?(@api_coverage) and
                  (@access_groups != [] or @access_clients != [] or @access_scopes != [])
              }
              layout="rows"
              size="xs"
            >
              <:item label="Groups">{list_text(@access_groups, "anyone")}</:item>
              <:item :if={@access_scopes != []} label="Scopes">
                <span class="font-mono">{Enum.join(@access_scopes, " ")}</span>
              </:item>
              <:item label="Clients">
                {list_text(user_names(@access_clients, @access_roster), "anyone")}
              </:item>
            </.alternera_detail_list>
          </section>
        <% end %>

        <section id={"#{@id}-pipeline-labels"}>
          <h3 class="alternera-flow-details-heading">Labels</h3>
          <p :if={@labels == [] and not @editing?} class="text-xs text-gray-500 dark:text-gray-400">
            None.
          </p>
          <div :if={not @editing? and @labels != []} class="flex flex-wrap gap-1.5">
            <span :for={{key, value} <- @labels} class="alternera-pill alternera-pill-gray font-mono">
              {key}{if value not in [nil, ""], do: "=" <> to_string(value)}
            </span>
          </div>
          <div :if={@editing?} class="space-y-1.5">
            <div
              :for={{key, value} <- @labels}
              id={"#{@id}-pipeline-label-#{key}"}
              class="flex items-center gap-1.5"
            >
              <span class="w-1/3 truncate font-mono text-xs text-gray-700 dark:text-gray-200">
                {key}
              </span>
              <input
                type="text"
                name="value"
                value={value}
                phx-blur="flow_set_label"
                phx-value-key={key}
                phx-target={@target}
                aria-label={"Value of label #{key}"}
                class="alternera-input-xs min-w-0 flex-1 font-mono"
              />
              <button
                type="button"
                phx-click="flow_remove_label"
                phx-value-key={key}
                phx-target={@target}
                class="alternera-icon-btn"
                aria-label={"Remove label #{key}"}
              >
                <.icon name="hero-trash" class="w-3.5 h-3.5" />
              </button>
            </div>
            <form
              id={"#{@id}-pipeline-add-label"}
              phx-submit="flow_add_label"
              phx-target={@target}
              class="flex items-center gap-1.5"
            >
              <input
                type="text"
                name="label[key]"
                placeholder="key"
                aria-label="New label's key"
                class="alternera-input-xs w-1/3 font-mono"
              />
              <input
                type="text"
                name="label[value]"
                placeholder="value"
                aria-label="New label's value"
                class="alternera-input-xs min-w-0 flex-1 font-mono"
              />
              <button type="submit" class="alternera-btn alternera-btn-secondary alternera-btn-xs">
                <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
              </button>
            </form>
            <div
              :if={@suggested_path}
              id={"#{@id}-pipeline-path-label-suggestion"}
              class="flex items-center gap-2 text-xs text-gray-500 dark:text-gray-300"
            >
              <span>Suggested:</span>
              <button
                type="button"
                phx-click="flow_add_path_label"
                phx-value-path={@suggested_path}
                phx-target={@target}
                class="alternera-btn alternera-btn-outline alternera-btn-xs min-w-0"
                title={"Add the label #{PathLabel.key()}: #{@suggested_path}"}
              >
                <.icon name="hero-plus" class="w-3 h-3 mr-1 flex-shrink-0" />
                <span class="truncate font-mono">{PathLabel.key()}: {@suggested_path}</span>
              </button>
            </div>
          </div>
        </section>

        <section id={"#{@id}-pipeline-match"}>
          <h3 class="alternera-flow-details-heading">Matches</h3>
          <.alternera_detail_list layout="rows" size="xs">
            <:item label="Host">{HostPatternField.display(@host_pattern)}</:item>
            <:item label="Conditions">{FlowGraph.conditions_text(@conditions, :infinity)}</:item>
          </.alternera_detail_list>
          <p class="mt-2 text-xs text-gray-500 dark:text-gray-400">
            The host and the conditions are in the <button
              type="button"
              id={"#{@id}-pipeline-open-match"}
              phx-click="select_node"
              phx-value-path="match"
              phx-target={@target}
              class="text-blue-600 hover:underline dark:text-blue-400"
            >Match box</button>.
          </p>
        </section>

        <%!-- The declared parameters and context: the editor's panels in
             edit mode, in a form as their fields send their own
             changes; listed otherwise. --%>
        <%= if @editing? do %>
          <form
            id={"#{@id}-pipeline-declarations"}
            phx-submit="flow_noop"
            phx-target={@target}
            class="space-y-2"
          >
            <Panels.parameters_panel
              parameters={@parameter_rows}
              continue?={Flow.pivot_kind(@flow.drawn_from) == :continue}
              undeclared={undeclared_reads(@flow.drawn_from, @parameter_rows)}
              errors={[]}
              read_only={false}
              collab={nil}
              myself={@target}
              dom_prefix={"#{@id}-"}
            />
            <Panels.context_panel
              context={@context_rows}
              undeclared={undeclared_writes(@flow.drawn_from, @context_rows)}
              errors={[]}
              read_only={false}
              collab={nil}
              myself={@target}
              dom_prefix={"#{@id}-"}
            />
          </form>
        <% else %>
          <section id={"#{@id}-pipeline-declarations"}>
            <h3 class="alternera-flow-details-heading">Declarations</h3>
            <.alternera_detail_list layout="rows" size="xs">
              <:item label="Parameters">{list_text(@parameters)}</:item>
              <:item label="Context">{list_text(@context)}</:item>
            </.alternera_detail_list>
          </section>
        <% end %>

        <%!-- What runs the pipeline besides traffic and calls, where it
             stands against the API definitions, and what a client may
             get back: read more than changed, so after the settings. --%>
        <PipelineSideSections.triggers_section
          :if={FlowTriggers.offered?(@flow)}
          prefix={@id}
          triggers={@flow.triggers}
          pipeline_id={@flow.pipeline.id}
          tenant_id={@flow.tenant_id}
          can_write={@flow.can_write?}
        />
        <%!-- Where the saved pipeline stands against the API definitions.
             Not while the canvas is hidden under Parallel or Text: the
             editor's Details column shows it there, and each one runs a
             drift report. --%>
        <.live_component
          :if={@api?}
          module={ApiSection}
          id={ApiSection.section_id(@id)}
          prefix={@id}
          pipeline={@flow.pipeline}
          tenant_id={@flow.tenant_id}
          current_user={@current_user}
          can_write={@flow.can_write?}
        />
        <PipelineSideSections.responses_section
          :if={@responses}
          id={"#{@id}-responses"}
          summary={@responses}
          source_attrs={@raises_source_attrs}
        />
      </div>
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :target, :any, required: true
  attr :editing?, :boolean, required: true

  defp linked_exchange(assigns) do
    linked = FlowState.linked_exchange_id(assigns.flow)

    last =
      case assigns.flow.last_match do
        {:ok, %{exchange_id: id}} when is_binary(id) -> id
        _none -> nil
      end

    assigns =
      assign(assigns,
        linked: linked,
        last: last,
        opened: if(assigns.flow.opened_exchange_id != linked, do: assigns.flow.opened_exchange_id)
      )

    ~H"""
    <section id={"#{@id}-linked-exchange"}>
      <h3 class="alternera-flow-details-heading">Connected exchange</h3>
      <%= if @linked do %>
        <div class="flex items-center gap-2">
          <span
            id={"#{@id}-linked-exchange-id"}
            class="min-w-0 flex-1 truncate font-mono text-xs text-gray-700 dark:text-gray-200"
          >
            {@linked}
          </span>
          <.copy_button
            id={"#{@id}-linked-exchange-copy"}
            text={@linked}
            title="Copy exchange ID"
            size={:sm}
          />
          <button
            :if={AlterneraWeb.Workbench.enabled?()}
            type="button"
            id={"#{@id}-linked-exchange-show"}
            data-workbench-open={"exchange:#{@linked}"}
            title="Show this exchange in a Workbench tab"
            class="alternera-btn alternera-btn-outline alternera-btn-xs shrink-0"
          >
            Show
          </button>
        </div>
      <% else %>
        <p id={"#{@id}-linked-exchange-none"} class="text-xs text-gray-500 dark:text-gray-400">
          No exchange connected.
        </p>
      <% end %>
      <%!-- Outside edit mode a writer still connects the last match or the
           exchange the flow was opened with, as Executions' Connect does. --%>
      <div
        :if={not @editing? and @flow.can_write? and ((@last && @last != @linked) || @opened)}
        id={"#{@id}-linked-exchange-connect"}
        class="mt-2 flex flex-wrap gap-2"
      >
        <button
          :if={@last && @last != @linked}
          type="button"
          id={"#{@id}-linked-exchange-last-match"}
          phx-click="flow_link_last_match"
          phx-target={@target}
          title="Connect the exchange this pipeline last matched: a copy of it is kept, so previews still work after the traffic is deleted"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <.icon name="hero-link" class="w-3.5 h-3.5 mr-1" /> Connect last match
        </button>
        <button
          :if={@opened}
          type="button"
          id={"#{@id}-link-opened-exchange"}
          phx-click="flow_link_opened"
          phx-target={@target}
          title="Connect this pipeline to the exchange the flow was opened with"
          class="alternera-btn alternera-btn-outline alternera-btn-xs"
        >
          <.icon name="hero-link" class="w-3.5 h-3.5 mr-1" /> Connect the opened exchange
        </button>
      </div>
      <div :if={@editing?} class="mt-2 space-y-2">
        <form
          id={"#{@id}-linked-exchange-form"}
          phx-submit="flow_link_exchange"
          phx-target={@target}
          class="flex flex-wrap gap-2"
        >
          <input
            type="text"
            name="exchange_id"
            placeholder="Paste Exchange ID"
            aria-label="Exchange id to connect"
            autocomplete="off"
            class="alternera-input-sm min-w-0 flex-1 basis-40 font-mono"
          />
          <button
            type="submit"
            id={"#{@id}-linked-exchange-update"}
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
          >
            Update
          </button>
        </form>
        <div class="flex flex-wrap gap-2">
          <button
            type="button"
            id={"#{@id}-linked-exchange-last-match"}
            phx-click="flow_link_last_match"
            phx-target={@target}
            disabled={is_nil(@last)}
            title={
              if @last,
                do: "Connect the exchange this pipeline last matched",
                else: "No match in the last day"
            }
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            Connect last match
          </button>
          <button
            :if={@linked}
            type="button"
            id={"#{@id}-linked-exchange-clear"}
            phx-click="flow_clear_link"
            phx-target={@target}
            data-confirm="Clear the connection to this exchange? Its copy goes with it. The preview and the step editors' suggestions will no longer use it."
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
          >
            Clear
          </button>
        </div>
        <p
          :if={@opened}
          id={"#{@id}-opened-exchange"}
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          Opened from exchange
          <code class="font-mono text-gray-700 dark:text-gray-200" title={@opened}>
            {String.slice(@opened, 0, 8)}
          </code>
          ·
          <button
            type="button"
            id={"#{@id}-link-opened-exchange"}
            phx-click="flow_link_opened"
            phx-target={@target}
            title="Connect this pipeline to the exchange the flow was opened with"
            class="font-medium text-blue-600 hover:text-blue-800 hover:underline dark:text-blue-400 dark:hover:text-blue-300"
          >
            Connect it
          </button>
        </p>
      </div>
    </section>
    """
  end

  defp over_limit_options, do: @over_limit
  defp log_level_options, do: @log_levels
  defp body_index_options, do: @body_index

  defp label(value, options) do
    case List.keyfind(options, value, 1) do
      {text, _value} -> text
      nil -> value
    end
  end

  defp ms(nil), do: "none"
  defp ms(value), do: "#{value} ms"

  defp bytes(nil), do: "the tenant's"
  defp bytes(value), do: "#{value} bytes"

  # The inputs the steps read, and the context names they write, that the
  # rows do not declare: what "Declare from the steps" would add.
  @doc """
  The inputs `pipeline`'s steps read that `rows` (its parameter rows) do
  not declare: what the parameters panel's "Declare from the steps" adds.
  """
  @spec undeclared_reads(map(), [map()]) :: [String.t()]
  def undeclared_reads(pipeline, rows) do
    declared = rows |> Declarations.names() |> Enum.reject(&(&1 in [nil, ""]))
    pipeline |> CallInputs.refs() |> Enum.reject(&(&1 in declared))
  end

  defp undeclared_writes(pipeline, rows) do
    declared = rows |> ContextDeclarations.names() |> Enum.reject(&(&1 in [nil, ""]))

    pipeline
    |> ContextRefs.write_sites()
    |> Enum.map(& &1.name)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in declared))
  end

  defp list_text(names, empty \\ "none")
  defp list_text([], empty), do: empty
  defp list_text(names, _empty), do: Enum.join(names, ", ")

  # A block's clients by name, an id the roster does not name as itself.
  defp user_names(ids, roster) do
    by_id = Map.new(roster.users, &{&1.id, &1.label})
    Enum.map(ids, &Map.get(by_id, &1, &1))
  end

  # Declared parameters and context entries, by name.
  defp names(list) when is_list(list) do
    Enum.flat_map(list, fn
      %{} = entry -> List.wrap(field(entry, "name"))
      _other -> []
    end)
  end

  defp names(_none), do: []

  # The save check's word on the name, on the field, once a save was refused.
  defp name_errors(%{save_tried?: true, draft: %{errors: %{"name" => _messages}} = draft}) do
    [name: {draft |> FlowEditing.problems() |> Enum.find("Name is required", &(&1 =~ "ame")), []}]
  end

  defp name_errors(_flow), do: []

  defp stringify(values),
    do:
      Map.new(values, fn {key, value} ->
        {key, if(is_nil(value), do: nil, else: to_string(value))}
      end)

  # The draft's document is string-keyed, the saved pipeline a struct.
  defp field(%{} = map, key) when is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  end
end
