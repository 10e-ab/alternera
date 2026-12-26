defmodule AlterneraWeb.PipelinesLive.Editor.DetailsColumn do
  @moduledoc """
  The pipeline editor's Details column (`PipelinesLive.Editor`), left of
  the steps: the source exchange and last match (`ActivityLinks`), the
  Connected Exchange box, the API section (`PipelinesLive.ApiSection`),
  the pipeline's own fields (name, description,
  priority, deadline, body limit, what over the limit does, how failures
  are logged), its access block (`AccessFields`), its labels, the Parameters and Context panels, where it
  nests, and its match conditions.

  A function component inside the editor's form: its fields post with the
  form's `validate` and `save`, its buttons go to the editor, whose
  `myself` it takes as `myself`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.PathLabel
  alias Alternera.Pipelines.Private
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.PipelinesLive.ApiSection
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.PipelinesLive.Editor.Draft
  alias AlterneraWeb.PipelinesLive.Editor.Layout
  alias AlterneraWeb.PipelinesLive.Editor.Panels
  alias AlterneraWeb.PipelinesLive.Editor.StepFields
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.PipelineSideSections

  @doc """
  The Details column, its strip while collapsed and its content.
  """
  attr :pipeline, :map, required: true, doc: "the pipeline as the editor holds it"
  attr :given_pipeline, :map, required: true, doc: "the pipeline as the editor was given it"
  attr :form, Phoenix.HTML.Form, required: true
  attr :sections, :map, required: true
  attr :collab, :map, required: true, doc: "the editing session's participants (`collab/1`)"
  attr :read_only, :boolean, required: true
  attr :linked_exchange_id, :string, required: true
  attr :exchange_id_input, :string, required: true
  attr :last_match, :any, required: true
  attr :last_match_exchange_id, :string, required: true

  attr :opened_exchange_id, :string,
    required: true,
    doc: "the exchange the editor was opened from, when it is readable"

  attr :preview_exchange_id, :string, required: true

  attr :suggested_path_label, :string,
    required: true,
    doc: "the path label offered to a new pipeline (`PathLabel.suggest/2`)"

  attr :new_label_key, :string, required: true
  attr :new_label_value, :string, required: true
  attr :parameter_errors, :list, required: true
  attr :context_errors, :list, required: true
  attr :nesting_pipelines, :list, required: true
  attr :condition_types, :list, required: true
  attr :client_options, :list, required: true
  attr :access_roster, :map, required: true, doc: "`AccessFields.roster/2`"
  attr :access_live, :any, default: :saved, doc: "`Releases.live_access/1`"

  attr :session_access_errors, :list,
    default: [],
    doc: "the draft's save check's `{field, message}` about the access fields"

  attr :body_matching_enabled, :boolean, required: true
  attr :body_match_max_bytes, :integer, required: true
  attr :tenant_id, :string, required: true
  attr :current_user, :any, required: true

  attr :can_write, :boolean,
    default: false,
    doc: "the user may write pipelines (the API section's actions)"

  attr :triggers, :list,
    default: nil,
    doc: "the triggers that run the pipeline (`FlowTriggers`); nil where none are offered"

  attr :responses, :map,
    default: nil,
    doc: "the possible responses and how a step they name is shown (`Sections.responses/1`)"

  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def details_column(assigns) do
    ~H"""
    <%!-- Left Column: Basic Fields + Conditions. Each column opens
        with a header row of one height
        (`Layout.column_header_class/0`):
        the source exchange and last match here, Steps beside
        it, the preview selector in the third, so the boxes
        under them start level. --%>
    <div
      id={@dom_prefix <> "pipeline-editor-column-details"}
      data-palette-section="Details"
      data-editor-column="details"
      class="min-w-0"
    >
      <Layout.column_strip
        column="details"
        label="Details"
        icon="hero-chevron-double-right"
        dom_prefix={@dom_prefix}
      />
      <div
        id={@dom_prefix <> "pipeline-editor-details-content"}
        data-editor-content="details"
        class="min-w-0 space-y-4"
      >
        <div class={Layout.column_header_class()} data-editor-header>
          <%!-- Read once the editor is connected. --%>
          <.live_component
            :if={@pipeline.id}
            module={AlterneraWeb.PipelinesLive.ActivityLinks}
            id={"pipeline-editor-activity-#{@pipeline.id}"}
            id_prefix={@dom_prefix <> "pipeline-editor-activity"}
            pipeline_id={@pipeline.id}
            source_exchange_id={@linked_exchange_id}
            copy_at={linked_copy_at(@given_pipeline, @linked_exchange_id)}
            tenant_id={@tenant_id}
            current_user={@current_user}
            editor_last_match={@last_match}
            refresh_target={@myself}
            dom_prefix={@dom_prefix}
          />
          <Layout.column_collapse
            column="details"
            class="ml-auto"
            label="Details"
            icon="hero-chevron-double-left"
            dom_prefix={@dom_prefix}
          />
        </div>
        <Layout.linked_exchange_box
          linked_exchange_id={@linked_exchange_id}
          exchange_id_input={@exchange_id_input}
          saved?={not is_nil(@pipeline.id)}
          last_match_exchange_id={@last_match_exchange_id}
          opened_exchange_id={@opened_exchange_id}
          myself={@myself}
          dom_prefix={@dom_prefix}
        />
        <div class="relative">
          <label
            for={@dom_prefix <> "pipeline_name"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Name
          </label>
          <input
            type="text"
            id={@dom_prefix <> "pipeline_name"}
            name="pipeline[name]"
            value={@form[:name].value}
            data-editing-node="meta"
            data-editing-field="name"
            phx-debounce="300"
            required
            class="alternera-input w-full"
            placeholder="Enter pipeline name"
          />
          <EditingPresence.in_field collab={@collab} node="meta" field="name" />
        </div>

        <div class="relative">
          <label
            for={@dom_prefix <> "pipeline_description"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Description (Optional)
          </label>
          <textarea
            id={@dom_prefix <> "pipeline_description"}
            name="pipeline[description]"
            rows="2"
            data-editing-node="meta"
            data-editing-field="description"
            phx-debounce="300"
            class="alternera-input w-full"
            placeholder="Enter pipeline description"
          >{@form[:description].value}</textarea>
          <EditingPresence.in_field collab={@collab} node="meta" field="description" />
        </div>

        <%!-- One row for the three numbers; each help sentence sits
           behind the ⓘ next to its label (`Panels.field_hint/1`) and is
           still read out through aria-describedby. --%>
        <div class="grid grid-cols-[minmax(0,3fr)_minmax(0,4fr)_minmax(0,5fr)] gap-2">
          <div class="relative min-w-0">
            <div class="flex items-center gap-1 mb-1">
              <label
                for={@dom_prefix <> "pipeline_priority"}
                class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
              >
                Priority
              </label>
              <Panels.field_hint id={@dom_prefix <> "pipeline_priority-hint"}>
                Lower runs first: a pipeline with a lower number is tried before one with a higher number.
              </Panels.field_hint>
            </div>
            <input
              type="number"
              id={@dom_prefix <> "pipeline_priority"}
              name="pipeline[priority]"
              value={@form[:priority].value}
              min="1"
              max="1000"
              data-editing-node="meta"
              data-editing-field="priority"
              phx-debounce="300"
              required
              aria-describedby={@dom_prefix <> "pipeline_priority-hint"}
              class="alternera-input-sm w-full"
              placeholder="100"
            />
            <EditingPresence.in_field collab={@collab} node="meta" field="priority" />
          </div>

          <div class="relative min-w-0">
            <div class="flex items-center gap-1 mb-1">
              <label
                for={@dom_prefix <> "pipeline_deadline_ms"}
                class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
              >
                Deadline (ms)
              </label>
              <Panels.field_hint
                id={@dom_prefix <> "pipeline_deadline_ms-hint"}
                align="center"
              >
                The steps' time budget per exchange, across the request and the response; the wait for the upstream does not count.
              </Panels.field_hint>
            </div>
            <input
              type="number"
              id={@dom_prefix <> "pipeline_deadline_ms"}
              name="pipeline[deadline_ms]"
              value={@form[:deadline_ms].value}
              min="1"
              max="600000"
              data-editing-node="meta"
              data-editing-field="deadline_ms"
              phx-debounce="300"
              aria-describedby={@dom_prefix <> "pipeline_deadline_ms-hint"}
              class="alternera-input-sm w-full"
              placeholder="10000"
            />
            <EditingPresence.in_field collab={@collab} node="meta" field="deadline_ms" />
          </div>

          <div class="relative min-w-0">
            <div class="flex items-center gap-1 mb-1">
              <label
                for={@dom_prefix <> "pipeline_body_max_bytes"}
                class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
              >
                Body limit (bytes)
              </label>
              <Panels.field_hint
                id={@dom_prefix <> "pipeline_body_max_bytes-hint"}
                align="right"
              >
                The largest body this pipeline's body steps take; 0 for the proxy's ceiling on a held body (1 GiB unless the operator set another), empty for the tenant's body inspection cap. A body past the tenant's spool threshold is written to disk while the steps run.
              </Panels.field_hint>
            </div>
            <input
              type="number"
              id={@dom_prefix <> "pipeline_body_max_bytes"}
              name="pipeline[body_max_bytes]"
              value={@form[:body_max_bytes].value}
              min="0"
              data-editing-node="meta"
              data-editing-field="body_max_bytes"
              phx-debounce="300"
              aria-describedby={@dom_prefix <> "pipeline_body_max_bytes-hint"}
              class="alternera-input-sm w-full"
              placeholder="Tenant cap"
            />
            <EditingPresence.in_field collab={@collab} node="meta" field="body_max_bytes" />
          </div>
        </div>

        <%!-- Errors under the row: a column is too narrow to hold one. --%>
        <div
          :if={@form.errors[:deadline_ms] || @form.errors[:body_max_bytes]}
          class="-mt-2 space-y-1"
        >
          <p
            :for={{message, _opts} <- Keyword.get_values(@form.errors, :deadline_ms)}
            id={@dom_prefix <> "pipeline_deadline_ms-error"}
            class="text-xs text-red-600 dark:text-red-400"
          >
            Deadline {message}
          </p>
          <p
            :for={{message, _opts} <- Keyword.get_values(@form.errors, :body_max_bytes)}
            id={@dom_prefix <> "pipeline_body_max_bytes-error"}
            class="text-xs text-red-600 dark:text-red-400"
          >
            Body limit {message}
          </p>
        </div>

        <%!-- Shown with or without a limit: the policy also
           decides a body the proxy cannot hold for other
           reasons (the tenant's cap, transformations off, an
           undecodable coding, an event stream, a 206). --%>
        <div class="relative">
          <div class="flex items-center gap-1 mb-1">
            <label
              for={@dom_prefix <> "pipeline_over_limit"}
              class="text-sm font-medium text-gray-700 dark:text-gray-300"
            >
              Over the limit
            </label>
            <Panels.field_hint
              id={@dom_prefix <> "pipeline_over_limit-hint"}
              align="right"
            >
              What the body steps do with a body the proxy cannot hold: over this limit or the tenant's cap, body transformations off, a coding it cannot decode, an event stream or a 206. Warn holds every body whole (never streamed) and runs the steps on one over the limit, with a notice; a very large body can still fail on memory.
            </Panels.field_hint>
          </div>
          <select
            id={@dom_prefix <> "pipeline_over_limit"}
            name="pipeline[over_limit]"
            data-editing-node="meta"
            data-editing-field="over_limit"
            aria-describedby={@dom_prefix <> "pipeline_over_limit-hint"}
            class="alternera-input w-full"
          >
            {Phoenix.HTML.Form.options_for_select(
              [
                {"Refuse — fail the body step", "refuse"},
                {"Bypass — send the body on unchanged", "bypass"},
                {"Warn — run the steps anyway and notify", "warn"}
              ],
              @form[:over_limit].value || "refuse"
            )}
          </select>
          <EditingPresence.in_field collab={@collab} node="meta" field="over_limit" />
          <p
            :for={{message, _opts} <- Keyword.get_values(@form.errors, :over_limit)}
            id={@dom_prefix <> "pipeline_over_limit-error"}
            class="mt-1 text-xs text-red-600 dark:text-red-400"
          >
            Over the limit {message}
          </p>
        </div>

        <div class="relative">
          <div class="flex items-center gap-1 mb-1">
            <label
              for={@dom_prefix <> "pipeline_failure_log_level"}
              class="text-sm font-medium text-gray-700 dark:text-gray-300"
            >
              Log failures
            </label>
            <Panels.field_hint
              id={@dom_prefix <> "pipeline_failure_log_level-hint"}
              align="right"
            >
              The level the proxy's log records this pipeline's step failures at. Each failure is in the pipeline's execution either way; a step that crashed is always logged as an error.
            </Panels.field_hint>
          </div>
          <select
            id={@dom_prefix <> "pipeline_failure_log_level"}
            name="pipeline[failure_log_level]"
            data-editing-node="meta"
            data-editing-field="failure_log_level"
            aria-describedby={@dom_prefix <> "pipeline_failure_log_level-hint"}
            class="alternera-input w-full"
          >
            {Phoenix.HTML.Form.options_for_select(
              [
                {"Off", "off"},
                {"Debug (default)", "debug"},
                {"Info", "info"},
                {"Warning", "warning"},
                {"Error", "error"}
              ],
              @form[:failure_log_level].value || "debug"
            )}
          </select>
          <EditingPresence.in_field
            collab={@collab}
            node="meta"
            field="failure_log_level"
          />
          <p
            :for={{message, _opts} <- Keyword.get_values(@form.errors, :failure_log_level)}
            id={@dom_prefix <> "pipeline_failure_log_level-error"}
            class="mt-1 text-xs text-red-600 dark:text-red-400"
          >
            Log failures {message}
          </p>
        </div>

        <div
          :for={
            {field, label} <- [
              {"request_body_index", "Request body index"},
              {"response_body_index", "Response body index"}
            ]
          }
          class="relative"
        >
          <div class="flex items-center gap-1 mb-1">
            <label
              for={@dom_prefix <> "pipeline_" <> field}
              class="text-sm font-medium text-gray-700 dark:text-gray-300"
            >
              {label}
            </label>
            <Panels.field_hint id={@dom_prefix <> "pipeline_" <> field <> "-hint"} align="right">
              When the body's JSON index is built. Every later JSON path read of the exchange goes through it, so a large body is parsed once. Across matched pipelines Always wins over Off, and Off over Auto. Each execution records the value and whether an index was built.
            </Panels.field_hint>
          </div>
          <select
            id={@dom_prefix <> "pipeline_" <> field}
            name={"pipeline[#{field}]"}
            data-editing-node="meta"
            data-editing-field={field}
            aria-describedby={@dom_prefix <> "pipeline_" <> field <> "-hint"}
            class="alternera-input w-full"
          >
            {Phoenix.HTML.Form.options_for_select(
              [
                {"Auto — built when a step needs it for a JSON path", "auto"},
                {"Always — built before the first body step", "always"},
                {"Off — each JSON path read scans the body again", "off"}
              ],
              @form[String.to_existing_atom(field)].value || "auto"
            )}
          </select>
          <EditingPresence.in_field collab={@collab} node="meta" field={field} />
          <p
            :for={
              {message, _opts} <- Keyword.get_values(@form.errors, String.to_existing_atom(field))
            }
            id={@dom_prefix <> "pipeline_" <> field <> "-error"}
            class="mt-1 text-xs text-red-600 dark:text-red-400"
          >
            {label} {message}
          </p>
        </div>

        <%!-- Who may run the pipeline once it is picked (`AccessFields`). --%>
        <AccessFields.fields
          dom_prefix={@dom_prefix}
          api_coverage={access_coverage(@tenant_id, @pipeline, @sections, @form)}
          tenant_id={@tenant_id}
          groups={access_value(@form, :access_groups)}
          clients={access_value(@form, :access_clients)}
          scopes={access_value(@form, :access_scopes)}
          roster={@access_roster}
          live={@access_live}
          wrappers={access_wrappers(@pipeline, @sections, @form, @nesting_pipelines)}
          read_only={@read_only}
          target={@myself}
          collab={@collab}
          errors={access_errors(@form, @session_access_errors)}
        />

        <%!-- Labels Section --%>
        <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
          <div class="flex items-center justify-between mb-3">
            <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Labels
            </h3>
            <span class="text-xs text-gray-500 dark:text-gray-300">
              Key-value pairs to organize and filter pipelines
            </span>
          </div>

          <div class="space-y-2">
            <%!-- The id counts rather than names the label: a key is free
                 text, and an id may hold no space. --%>
            <div
              :for={
                {{key, value}, index} <-
                  Enum.with_index(Enum.sort(Map.get(@pipeline, :labels, %{})))
              }
              class="alternera-field-group relative flex items-center gap-2"
            >
              <label
                for={"#{@dom_prefix}pipeline-label-value-#{index}"}
                class="text-sm font-medium text-gray-700 dark:text-gray-300 min-w-0 flex-shrink-0"
              >
                {key}:
              </label>
              <input
                type="text"
                id={"#{@dom_prefix}pipeline-label-value-#{index}"}
                name={"label_value_#{key}"}
                value={value}
                data-editing-node="labels"
                data-editing-field={key}
                phx-keyup="update_label_value"
                phx-blur="update_label_value"
                phx-debounce="300"
                phx-value-key={key}
                phx-target={@myself}
                class="alternera-input-sm flex-1"
              />
              <button
                type="button"
                phx-click="remove_label"
                phx-value-key={key}
                phx-target={@myself}
                class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
                aria-label={"Remove label #{key}"}
              >
                <.icon name="hero-trash" class="h-3 w-3" />
              </button>
              <EditingPresence.in_field
                collab={@collab}
                node="labels"
                field={key}
                class="right-8 -top-2"
              />
            </div>

            <%!-- A new pipeline without a path label is offered its path
            condition's pattern (`PathLabel`); nothing is added unasked. The `:for`
            binds the suggestion once (none or one). --%>
            <div
              :for={
                path <-
                  if(@read_only, do: [], else: List.wrap(@suggested_path_label))
              }
              id={@dom_prefix <> "pipeline-path-label-suggestion"}
              class="flex items-center gap-2 text-xs text-gray-500 dark:text-gray-300"
            >
              <span>Suggested:</span>
              <button
                type="button"
                phx-click="add_path_label"
                phx-value-path={path}
                phx-target={@myself}
                class="alternera-btn alternera-btn-outline alternera-btn-xs min-w-0"
                title={"Add the label #{PathLabel.key()}: #{path}"}
              >
                <.icon name="hero-plus" class="w-3 h-3 mr-1 flex-shrink-0" />
                <span class="truncate font-mono">
                  {PathLabel.key()}: {path}
                </span>
              </button>
            </div>

            <%!-- Not a <form>: nesting forms is invalid HTML and would break
          the parent pipeline form's submit. Track field values via phx-blur
          and add the label with a phx-click button. --%>
            <div class="flex items-center gap-2">
              <input
                type="text"
                name="key"
                value={@new_label_key}
                phx-blur="update_new_label"
                phx-value-field="key"
                phx-target={@myself}
                aria-label="New label key"
                placeholder="Key (e.g., env)"
                class="alternera-input-sm flex-1 min-w-0"
              />
              <input
                type="text"
                name="value"
                value={@new_label_value}
                phx-blur="update_new_label"
                phx-value-field="value"
                phx-target={@myself}
                aria-label="New label value"
                placeholder="Value (e.g., prod)"
                class="alternera-input-sm flex-1 min-w-0"
              />
              <button
                type="button"
                phx-click="add_label"
                phx-target={@myself}
                data-palette-label="Add label"
                class="alternera-btn alternera-btn-primary alternera-btn-sm flex-shrink-0"
              >
                <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
              </button>
            </div>
          </div>
        </div>

        <Panels.parameters_panel
          parameters={Map.get(@pipeline, :parameters) || []}
          continue?={Draft.continue?(@sections)}
          undeclared={Draft.undeclared_reads(@sections, Map.get(@pipeline, :parameters) || [])}
          errors={@parameter_errors}
          read_only={@read_only}
          collab={@collab}
          myself={@myself}
          dom_prefix={@dom_prefix}
        />

        <Panels.context_panel
          context={Map.get(@pipeline, :context) || []}
          undeclared={Draft.undeclared_context_writes(@sections, Map.get(@pipeline, :context) || [])}
          errors={@context_errors}
          read_only={@read_only}
          collab={@collab}
          myself={@myself}
          dom_prefix={@dom_prefix}
        />

        <Panels.nesting_section
          pipeline={@pipeline}
          sections={@sections}
          form={@form}
          nesting_pipelines={@nesting_pipelines}
          exchange_id={@preview_exchange_id}
          dom_prefix={@dom_prefix}
        />

        <%!-- Conditions Section: the host the pipeline matches,
           then the condition editor (`Components.ConditionEditor`),
           shared with the branches and catches. The tests editor
           lays its Match Conditions out the same way. --%>
        <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
          <div class="flex items-center justify-between mb-3">
            <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Match Conditions
            </h3>
            <ConditionEditor.picker
              id={@dom_prefix <> "pipeline-add-condition-picker"}
              types={@condition_types}
              target={@myself}
              aria_label="Add match condition"
            />
          </div>

          <%!-- The host pattern is one field: its two choices and
             the pattern travel as one `set_meta`. --%>
          <fieldset
            id={@dom_prefix <> "pipeline-host-editing-field"}
            data-editing-node="meta"
            data-editing-field="host_pattern"
            class="relative min-w-0 border-0 p-0"
          >
            <Panels.host_pattern_field
              form={@form}
              myself={@myself}
              class="mb-4"
              dom_prefix={@dom_prefix}
            />
            <%!-- Between the label and the host choices. --%>
            <EditingPresence.in_field
              collab={@collab}
              node="meta"
              field="host_pattern"
              class="left-28 top-0.5"
            />
          </fieldset>

          <fieldset
            id={@dom_prefix <> "pipeline-private-editing-field"}
            data-editing-node="meta"
            data-editing-field="private"
            class="relative min-w-0 border-0 p-0"
          >
            <Panels.pipeline_private_switch form={@form} dom_prefix={@dom_prefix} />
            <EditingPresence.in_field
              collab={@collab}
              node="meta"
              field="private"
              class="left-20 top-0"
            />
          </fieldset>

          <ConditionEditor.rows
            text_event="keyup"
            id_prefix={@dom_prefix <> "pipeline-condition-"}
            conditions={Map.get(@pipeline, :conditions) || %{}}
            target={@myself}
            client_options={@client_options}
            editing_field="condition"
          >
            <:presence :let={{_key, condition}}>
              <StepFields.condition_presence collab={@collab} condition={condition} />
            </:presence>
          </ConditionEditor.rows>
          <Panels.pipeline_body_matching_note
            conditions={Map.get(@pipeline, :conditions, %{})}
            enabled={@body_matching_enabled}
            max_bytes={@body_match_max_bytes}
            tenant_id={@tenant_id}
            dom_prefix={@dom_prefix}
          />
        </div>

        <%!-- What runs the pipeline besides traffic and calls, where the
             saved pipeline stands against the API definitions (not for a
             private one, which no request reaches), and what a client may
             get back: the sections the flow's Pipeline panel ends with. --%>
        <PipelineSideSections.triggers_section
          :if={@triggers}
          prefix={@dom_prefix <> "pipeline-editor"}
          triggers={@triggers}
          pipeline_id={@pipeline.id}
          tenant_id={@tenant_id}
          can_write={@can_write}
        />
        <.live_component
          :if={
            @pipeline.id && not Private.private?(@given_pipeline) &&
              not FlowRequestDraft.draft?(@given_pipeline)
          }
          module={ApiSection}
          id={ApiSection.editor_section_id(@dom_prefix, @pipeline.id)}
          prefix={@dom_prefix <> "pipeline-editor"}
          pipeline={@given_pipeline}
          tenant_id={@tenant_id}
          current_user={@current_user}
          can_write={@can_write}
        />
        <PipelineSideSections.responses_section
          :if={@responses}
          id={@dom_prefix <> "pipeline-responses"}
          summary={@responses.summary}
          source_attrs={@responses.source_attrs}
        />
      </div>
    </div>
    """
  end

  # The pipelines that may wrap this one as the draft stands, for the
  # Access block's summary of the blocks a request meets (`Panels`'
  # nesting section works them out the same way).
  defp access_wrappers(_pipeline, _sections, _form, []), do: []

  defp access_wrappers(pipeline, sections, form, nesting_pipelines) do
    stored = Draft.stored_sections(sections)
    Nesting.wrappers(Draft.nesting_subject(pipeline, stored, form), nesting_pipelines)
  end

  # An API that checks access and covers the pipeline as the form holds
  # it (`AccessTable.coverage/2`, an ETS read once the table is kept).
  defp access_coverage(tenant_id, pipeline, sections, form) do
    AccessTable.coverage(
      tenant_id,
      Draft.nesting_subject(pipeline, Draft.stored_sections(sections), form)
    )
  end

  # The block as the form holds it: the cast value, else the pipeline's.
  defp access_value(form, field) do
    case Ecto.Changeset.get_field(form.source, field) do
      list when is_list(list) -> list
      _none -> []
    end
  end

  # Each access field's errors: the form's own, or else the draft's save
  # check's. A form rebuilt from the draft (on joining it, after another
  # participant's edit) has not checked the fields, and the check is the
  # only one that says what is wrong; the two use the same words
  # (`Pipelines.Access`), so a field never shows both.
  defp access_errors(form, session_errors) do
    for field <- [:access_groups, :access_scopes, :access_clients],
        message <- access_messages(form, session_errors, field),
        do: message
  end

  defp access_messages(form, session_errors, field) do
    case Keyword.get_values(form.errors, field) do
      [] -> for {^field, message} <- session_errors, do: access_error(field, message, [])
      own -> Enum.map(own, fn {message, opts} -> access_error(field, message, opts) end)
    end
  end

  defp access_error(field, message, opts) do
    text =
      Enum.reduce(opts, message, fn {key, value}, text ->
        String.replace(text, "%{#{key}}", to_string(value))
      end)

    label =
      case field do
        :access_groups -> "Groups"
        :access_scopes -> "Scopes"
        :access_clients -> "Clients"
      end

    "#{label}: #{text}"
  end

  # The time of the saved pipeline's copy of its linked exchange, while the
  # editor still links that exchange.
  defp linked_copy_at(given, linked_exchange_id) do
    if linked_exchange_id && Map.get(given, :source_exchange_id) == linked_exchange_id,
      do: Map.get(given, :linked_exchange_snapshot_at)
  end
end
