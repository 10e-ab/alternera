defmodule AlterneraWeb.Components.PipelineExecutionComponents do
  @moduledoc """
  Components for displaying pipeline executions.
  Used by the Executions tab on the Pipelines page.
  """
  use Phoenix.Component
  import AlterneraWeb.Components.Duration, only: [format_us: 1, format_ms: 1]
  use Gettext, backend: AlterneraWeb.Gettext

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  import AlterneraWeb.Components.Disclosure,
    only: [collapse_toggle: 1, disclosure_chevron: 1]

  import AlterneraWeb.Components.Callout, only: [callout: 1]
  import AlterneraWeb.Components.OutsideMark, only: [outside_mark: 1]

  import AlterneraWeb.Components.FilterActions,
    only: [clear_filters_button: 1, pause_button: 1, refresh_button: 1]

  import AlterneraWeb.AlterneraCoreComponents,
    only: [alternera_pagination: 1, alternera_detail_list: 1]

  import AlterneraWeb.AlterneraButton
  import AlterneraWeb.Components.ExecutionModeBadge
  import AlterneraWeb.Components.AlterneraDetailsView
  import AlterneraWeb.Components.AlterneraExpandableTable
  import AlterneraWeb.Components.HttpExchangeComponents, only: [method_badge: 1]
  import AlterneraWeb.CoreComponents, only: [format_integer: 1]
  import AlterneraWeb.Filters.AlterneraFilterTextInput
  import AlterneraWeb.Filters.RangeSelect
  import AlterneraWeb.Filters.AlterneraFilterSelect

  alias Alternera.DataMasker
  alias Alternera.DataRedactor
  alias Alternera.Pipelines.CalledPipelines
  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.DeletedNames
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.StepVars
  alias Alternera.Pipelines.Triggers.Verdict
  alias Alternera.Plugin.Editor.CappedText
  alias Alternera.Plugin.Location
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias AlterneraWeb.Components.BeforeAfterComponents
  alias AlterneraWeb.Components.CacheOutcome
  alias AlterneraWeb.Components.CallResponse
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Components.ExchangeChanges
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.OutsideMark
  alias AlterneraWeb.Components.RecordedClientFields
  alias AlterneraWeb.Live.Hooks.SaveExecutionTestHook
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.XmlFormatter
  alias Phoenix.LiveView.JS

  # The list's name with what started its executions, which the collapsed
  # filter panel would otherwise hide along with the "Started by" select.
  defp executions_heading(%{"source" => "triggered"}),
    do: "Pipeline executions started by a trigger"

  defp executions_heading(%{"source" => "async"}),
    do: "Pipeline executions started by an Async step"

  defp executions_heading(%{"source" => "traffic"}),
    do: "Pipeline executions started by traffic"

  defp executions_heading(_filters), do: "Pipeline executions"

  # Helper to check if an Ash relationship is loaded
  defp loaded?(%Ash.NotLoaded{}), do: false
  defp loaded?(nil), do: false
  defp loaded?(_), do: true

  @doc """
  Renders a table of pipeline executions with filters and pagination.
  """
  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :time_range, :any, default: 60
  attr :time_anchor, :any, default: nil, doc: "See `AlterneraWeb.Periods`"
  attr :date_from, :string, default: ""
  attr :date_to, :string, default: ""
  attr :page, :integer, default: 1
  attr :per_page, :integer, default: 20
  attr :has_next_page, :boolean, default: false
  attr :new_executions_count, :integer, default: 0
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :pipelines_filters, :map, default: %{}
  attr :pipelines_active_filter_count, :integer, default: 0
  attr :return_to, :string, default: nil
  attr :filters_collapsed, :boolean, default: false
  attr :filter_errors, :map, default: %{}
  attr :target, :any, default: nil
  attr :loading, :boolean, default: false
  attr :scan_capped_from, :any, default: nil
  attr :scan_cap_limit, :any, default: nil

  attr :environments, :list,
    default: nil,
    doc:
      "The environments for the Environment filter (`EnvironmentTag.stages/2`); nil hides the filter"

  attr :changes, :map,
    default: %{},
    doc:
      "Per expanded execution id, what the pipelines changed on its exchange (`ExchangeChanges.t()`). Read when the row expands; a row without an entry shows its steps and details alone."

  attr :viewer, :any,
    default: nil,
    doc:
      "the signed-in user: with one, each call a step made gets a toggle that reads its response from the call's exchange as that user (`CallResponse`); none without"

  attr :expanded_rows, :any,
    default: nil,
    doc:
      "MapSet of expanded row ids. Passing it switches the table to server-driven expansion, which is what lets an expanded row survive a re-render (the client-side hook cannot)."

  slot :help,
    doc: "A help link for the filter card's header, shown collapsed and expanded alike"

  def pipeline_executions_table(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Filter Panel --%>
      <div
        data-palette-section="Filters"
        class={[
          "alternera-card transition-all",
          if(@filters_collapsed, do: "px-3 py-1.5", else: "p-4")
        ]}
      >
        <div class={[
          "flex items-center gap-2",
          !@filters_collapsed && "mb-4"
        ]}>
          <.collapse_toggle
            collapsed={@filters_collapsed}
            title="Filters"
            label="filters"
            count={@pipelines_active_filter_count}
            subtitle="Filter applied pipelines"
            phx-click="toggle_filters"
            phx-target={@target}
            data-palette-section="Actions"
            class="flex-1 min-w-0"
          >
            <span :if={@filters_collapsed} class="text-sm text-gray-500 dark:text-gray-300">
              <%= if @loading do %>
                Loading...
              <% else %>
                {executions_heading(@pipelines_filters)}
              <% end %>
            </span>
          </.collapse_toggle>
          {render_slot(@help)}
          <.clear_filters_button
            :if={@filters_collapsed}
            disabled={@pipelines_active_filter_count == 0}
            compact
            phx-click="clear_executions_filters"
            phx-target={@target}
          />
          <.pause_button
            :if={@filters_collapsed}
            paused={@paused}
            compact
            phx-click="toggle_pause"
            phx-target={@target}
          />
          <.refresh_button
            :if={@filters_collapsed}
            disabled={map_size(@filter_errors) > 0}
            loading={@loading}
            compact
            phx-click="refresh"
            phx-target={@target}
          />
        </div>

        <%!-- A plain <form>, not <.form>: without an action `form/1` renders only
             its attributes, fused into one dynamic that is re-sent whenever
             anything inside the form changes. --%>
        <form
          :if={!@filters_collapsed}
          phx-change="update_executions_filters"
          phx-debounce="300"
          phx-target={@target}
          id="pipeline-executions-filter-form"
        >
          <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-7 gap-4">
            <%!-- What started the run: proxied traffic, a trigger or an Async step --%>
            <.alternera_filter_select
              label="Started by"
              id="pipeline-executions-source"
              name="pipelines_filters[source]"
              value={Map.get(@pipelines_filters, "source") || "all"}
              default="all"
              options={[
                {"All", "all"},
                {"Traffic", "traffic"},
                {"Trigger", "triggered"},
                {"Async step", "async"}
              ]}
            />

            <%!-- Pipeline Name Search --%>
            <.alternera_filter_text_input
              label="Pipeline Name"
              name="pipelines_filters[pipeline_name]"
              value={Map.get(assigns, :pipelines_filters, %{}) |> Map.get("pipeline_name", "")}
              placeholder="pipeline1|pipeline2"
            />

            <%!-- Host Filter --%>
            <.alternera_filter_text_input
              label="Host"
              name="pipelines_filters[host]"
              value={Map.get(assigns, :pipelines_filters, %{}) |> Map.get("host", "")}
              placeholder="google|api"
            />

            <%!-- Path Search --%>
            <.alternera_filter_text_input
              label="Path"
              name="pipelines_filters[path]"
              value={Map.get(assigns, :pipelines_filters, %{}) |> Map.get("path", "")}
              placeholder="/api|/users"
            />

            <%!-- Exchange ID Filter --%>
            <.alternera_filter_text_input
              label="Exchange ID"
              name="pipelines_filters[exchange_id]"
              value={Map.get(assigns, :pipelines_filters, %{}) |> Map.get("exchange_id", "")}
              placeholder="UUID..."
            />

            <%!-- Status Filter --%>
            <.alternera_filter_select
              label="Status"
              name="pipelines_filters[status]"
              value={Map.get(assigns, :pipelines_filters, %{}) |> Map.get("status", "all")}
              default="all"
              options={[
                {"All", "all"},
                {"Success", "success"},
                {"Error", "error"}
              ]}
            />

            <%!-- The environment the exchange ran in, copied onto the row --%>
            <.alternera_filter_select
              :if={@environments}
              label="Environment"
              id="pipeline-executions-environment"
              name="pipelines_filters[environment]"
              value={Map.get(@pipelines_filters, "environment") || ""}
              options={EnvironmentTag.filter_options(@environments)}
            />

            <%!-- Time Range --%>
            <.range_select
              id="pipeline-executions-time-range"
              class="col-span-2"
              name="time_range"
              range={@time_range}
              anchor={@time_anchor}
              date_from={@date_from}
              date_to={@date_to}
              timezone={@timezone}
              step_target={@target}
              phx-change="change_executions_time_range"
              phx-target={@target}
            />
            <%!-- Custom Date Range Inputs --%>
            <div :if={@time_range == :custom or @time_range == "custom"}>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                From
              </label>
              <input
                aria-label="From"
                type="datetime-local"
                name="pipelines_date_from"
                value={@date_from}
                phx-change="change_executions_date_range"
                phx-target={@target}
                class={[
                  "alternera-input w-full text-sm",
                  Map.get(@filter_errors, :date_from) && "alternera-input-error"
                ]}
              />
              <p
                :if={Map.get(@filter_errors, :date_from)}
                class="mt-1 text-xs text-red-600 dark:text-red-400"
              >
                {Map.get(@filter_errors, :date_from)}
              </p>
            </div>
            <div :if={@time_range == :custom or @time_range == "custom"}>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                To
              </label>
              <input
                aria-label="To"
                type="datetime-local"
                name="pipelines_date_to"
                value={@date_to}
                phx-change="change_executions_date_range"
                phx-target={@target}
                class={[
                  "alternera-input w-full text-sm",
                  Map.get(@filter_errors, :date_to) && "alternera-input-error"
                ]}
              />
              <p
                :if={Map.get(@filter_errors, :date_to)}
                class="mt-1 text-xs text-red-600 dark:text-red-400"
              >
                {Map.get(@filter_errors, :date_to)}
              </p>
            </div>
          </div>

          <%!-- Filter Actions --%>
          <div class="flex flex-wrap items-center justify-between gap-2 mt-4">
            <div class="text-sm text-gray-600 dark:text-gray-300">
              <%= if @loading do %>
                Loading...
              <% else %>
                {executions_heading(@pipelines_filters)}
              <% end %>
            </div>
            <div class="flex items-center gap-2">
              <span
                :if={Map.get(assigns, :pipelines_active_filter_count, 0) > 0}
                class="px-2 py-1 text-xs bg-blue-600 text-white rounded-full whitespace-nowrap"
              >
                {Map.get(assigns, :pipelines_active_filter_count, 0)} active {if Map.get(
                                                                                   assigns,
                                                                                   :pipelines_active_filter_count,
                                                                                   0
                                                                                 ) == 1,
                                                                                 do: "filter",
                                                                                 else: "filters"}
              </span>
              <.clear_filters_button
                disabled={Map.get(assigns, :pipelines_active_filter_count, 0) == 0}
                phx-click="clear_executions_filters"
                phx-target={@target}
              />
              <span
                :if={Map.get(assigns, :paused, false) && Map.get(assigns, :pending_updates, 0) > 0}
                class="px-2 py-1 text-xs bg-amber-700 text-white rounded-full animate-pulse whitespace-nowrap"
              >
                {Map.get(assigns, :pending_updates, 0)} pending
              </span>
              <.pause_button
                paused={Map.get(assigns, :paused, false)}
                phx-click="toggle_pause"
                phx-target={@target}
              />
              <.refresh_button
                id="pipeline-executions-refresh"
                disabled={map_size(@filter_errors) > 0}
                loading={@loading}
                phx-click="refresh"
                phx-target={@target}
              />
              <.link
                id="pipeline-executions-open-in-search"
                navigate={executions_search_path(assigns)}
                title="Search and chart these executions over the whole history"
                class="alternera-btn alternera-filter-btn alternera-btn-neutral"
              >
                <.icon name="hero-chart-bar" class="w-4 h-4 mr-1.5" /> Open in Search
              </.link>
            </div>
          </div>
        </form>
      </div>

      <%!-- Scan cap indicator --%>
      <div
        :if={@scan_capped_from}
        class="mb-2 flex items-center gap-1.5 text-xs text-amber-600 dark:text-amber-400"
      >
        <.icon name="hero-exclamation-triangle-mini" class="w-4 h-4 flex-shrink-0" />
        <span>
          Filtered search limited to most recent {format_integer(@scan_cap_limit)} rows
          (from {AlterneraWeb.ProxyMonitor.Shared.ScanCap.format_scan_cap_time(
            @scan_capped_from,
            @timezone
          )}).
          Use
          <.link
            navigate="/search"
            class="underline hover:text-amber-700 dark:hover:text-amber-300"
          >
            Search
          </.link>
          for full history.
        </span>
      </div>

      <%!-- Executions Table --%>
      <.alternera_expandable_table
        id="pipeline-executions-stream"
        expanded_ids={@expanded_rows}
        expand_event="toggle_expand"
        expand_target={@target}
        rows={@stream}
        row_id={fn execution -> execution.id end}
        empty_message="No pipeline executions to display"
        timezone={@timezone}
      >
        <:col label="Timestamp" class="hidden sm:block w-60" type="datetime" field={:inserted_at}>
        </:col>
        <%!-- Pipeline and Path share what the fixed columns leave, each with a
             floor: without one the fixed columns took the whole row at widths
             just above a breakpoint and these two shrank to nothing. For the
             same reason Host and Method wait for xl, Caller and Mode for 2xl
             and Reductions for 1700px: each step leaves the two their floors.
             Pipeline takes twice Path's share: its name shares the cell with
             its pills. --%>
        <:col :let={execution} label="Pipeline" class="flex-[2] min-w-48">
          <div class="flex items-center gap-2 min-w-0">
            <span class="font-medium truncate" title={get_pipeline_name(execution)}>
              {get_pipeline_name(execution)}
            </span>
            <%!-- A literal pill rather than <.alternera_badge>: this renders
                 inside a stream row. --%>
            <span
              :if={execution_revision(execution)}
              title="The revision of the pipeline that ran"
              class="alternera-pill alternera-pill-gray font-mono flex-shrink-0"
            >
              rev {execution_revision(execution)}
            </span>
            <span
              :if={PipelineExecution.draft_run?(execution)}
              title="A draft of the pipeline ran, asked for with Send request or an Alternera-Draft header"
              class="alternera-pill alternera-pill-gray flex-shrink-0"
            >
              Draft
            </span>
            <span
              :if={PipelineExecution.async_run?(execution)}
              id={"pipeline-execution-async-#{execution.id}"}
              title={async_run_title(execution)}
              class="alternera-pill alternera-pill-indigo flex-shrink-0"
            >
              async run
            </span>
            <span
              :if={PipelineExecution.consumed(execution)}
              id={"pipeline-execution-message-#{execution.id}"}
              title={consumed_title(execution)}
              class="alternera-pill alternera-pill-teal flex-shrink-0"
            >
              message
            </span>
          </div>
        </:col>
        <%!-- The exchange's client, copied onto the row: its name, or its reference
             when it had none; the reference in the tooltip. --%>
        <:col :let={execution} label="Client" class="hidden 2xl:block w-36">
          <div
            :if={RecordedClientFields.client_label(execution)}
            class="truncate"
            title={Map.get(execution, :client_ref)}
          >
            {RecordedClientFields.client_label(execution)}
          </div>
          <span :if={!RecordedClientFields.client_label(execution)} class="text-gray-400">-</span>
        </:col>
        <:col :let={execution} label="Host" class="hidden xl:block w-48">
          <div class="truncate font-mono">
            {get_host_from_url(execution.original_url)}
          </div>
        </:col>
        <:col :let={execution} label="Method" class="hidden xl:block w-24">
          <.method_badge method={execution.method || "GET"} />
        </:col>
        <:col :let={execution} label="Path" class="hidden lg:block flex-1 min-w-32">
          <div
            class="truncate font-mono"
            title={get_path_from_url(shown_url(execution, :original_url))}
          >
            {get_path_from_url(shown_url(execution, :original_url))}
          </div>
        </:col>
        <:col :let={execution} label="Status" class="w-28">
          <%!-- Literal spans rather than <.icon>: this renders inside a
               stream row, where a static class is shared across the diff. --%>
          <span
            :if={execution.success}
            class="alternera-pill alternera-pill-round alternera-pill-green"
          >
            <span class="hero-check-circle w-3 h-3 mr-1" /> Success
          </span>
          <span
            :if={!execution.success}
            class="alternera-pill alternera-pill-round alternera-pill-red"
            title={execution.error_message}
          >
            <span class="hero-x-circle w-3 h-3 mr-1" /> Failed
          </span>
        </:col>
        <:col :let={execution} label="Mode" class="hidden 2xl:block w-40">
          <.execution_mode_badge
            mode={execution_evaluation_mode(execution)}
            version={execution_compiled_version(execution)}
            subject="pipeline"
          />
        </:col>
        <%!-- "Engine time", not "Duration": this is the whole cascade's engine
             window, written identically to every row of a multi-pipeline cascade,
             so an unqualified label reads as a per-pipeline cost repeated three
             times. The detail view calls it "Total Pipeline Engine Time". --%>
        <:col :let={execution} label="Engine time" class="hidden md:block w-32">
          <span :if={execution.execution_time_us}>
            {format_us(execution.execution_time_us)}
          </span>
          <span :if={!execution.execution_time_us} class="text-gray-400">-</span>
        </:col>
        <%!-- This pipeline's own steps, unlike the engine time: the work
             counter (`Plugin.Provisional.Reductions`) builds are compared on. --%>
        <:col :let={execution} label="Reductions" class="hidden min-[1700px]:block w-28">
          <span
            :if={execution_reductions(execution)}
            class="font-mono"
            title={"#{FormatHelpers.format_reductions_exact(execution_reductions(execution))} reductions in this pipeline's steps"}
          >
            {FormatHelpers.format_reductions(execution_reductions(execution))}<.outside_mark
              :if={execution_outside_title(execution)}
              title={execution_outside_title(execution)}
            />
          </span>
          <span :if={!execution_reductions(execution)} class="text-gray-400">-</span>
        </:col>
        <:expanded :let={execution}>
          <.pipeline_execution_row_details
            execution={execution}
            changes={Map.get(@changes, to_string(execution.id))}
            timezone={@timezone}
            return_to={@return_to}
            viewer={@viewer}
          />
        </:expanded>
      </.alternera_expandable_table>

      <%!-- New Executions Notification --%>
      <div
        :if={@page != 1 && Map.get(assigns, :new_executions_count, 0) > 0}
        class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-blue-500 rounded-lg p-4 mb-4 flex items-center justify-between"
      >
        <div class="flex items-center gap-3">
          <.icon name="hero-information-circle" class="w-5 h-5 text-blue-600 dark:text-blue-400" />
          <div>
            <p class="text-sm font-medium text-blue-700 dark:text-blue-400">
              {Map.get(assigns, :new_executions_count, 0)} new {if Map.get(
                                                                     assigns,
                                                                     :new_executions_count,
                                                                     0
                                                                   ) ==
                                                                     1,
                                                                   do: "pipeline execution",
                                                                   else: "pipeline executions"}
            </p>
            <p class="text-xs text-gray-700 dark:text-gray-300">
              New pipeline executions are only shown on page 1
            </p>
          </div>
        </div>
        <.alternera_button
          variant="outline"
          size="sm"
          phx-click="pipelines_page_change"
          phx-target={@target}
          phx-value-page="1"
        >
          Go to Page 1
        </.alternera_button>
      </div>

      <%!-- Pagination Controls --%>
      <.alternera_pagination
        current_page={@page}
        has_next_page={@has_next_page}
        per_page={@per_page}
        page_event="pipelines_page_change"
        target={@target}
      />
    </div>
    """
  end

  @doc """
  Renders the expanded detail view for a single pipeline execution.

  Shared by the Executions tab on the Pipelines page (expanded table rows,
  through `pipeline_execution_row_details/1`) and the pipeline-executions
  modal opened from an HTTP exchange's details.
  """
  attr :execution, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :return_to, :string, default: nil

  attr :show_action_buttons, :boolean,
    default: true,
    doc:
      "View Exchange / View pipeline action row. Hidden in the pipeline-executions modal, which is opened FROM the exchange and whose footer carries its own View pipeline action, and in the Executions tab's expanded row, which puts the row under both of its columns"

  attr :url_transformation, :boolean,
    default: true,
    doc:
      "The URL Transformation column with the steps under it. The pipeline-executions modal and the Executions tab's expanded row turn it off: their Changes view shows the URL with everything else, and the steps get a section of their own"

  attr :stacked, :boolean,
    default: false,
    doc: "One column (the modal's), instead of two from `lg`"

  attr :viewer, :any,
    default: nil,
    doc:
      "the signed-in user: with one, each call a step made gets a toggle that reads its response from the call's exchange as that user (`CallResponse`); none without"

  attr :show_steps, :boolean,
    default: true,
    doc:
      "The steps section (with `url_transformation={false}`). The modal and the Executions tab's expanded row turn it off and draw `steps_section/1` in their right column, above the changes"

  def pipeline_execution_details(assigns) do
    assigns = assign(assigns, :steps, steps_with_body_outcomes(assigns.execution))

    ~H"""
    <div id={"pipeline-execution-#{@execution.id}"}>
      <.details_grid cols={if @stacked, do: 1, else: 2}>
        <%!-- The steps, when the caller does not draw them elsewhere
              (`steps_section/1`) --%>
        <.steps_section
          :if={not @url_transformation and @show_steps}
          execution={@execution}
          return_to={@return_to}
          viewer={@viewer}
        />

        <%!-- Left Column: URL Transformation --%>
        <.details_section :if={@url_transformation} title="URL Transformation">
          <.details_field
            label="Original URL"
            value={shown_url(@execution, :original_url)}
            id={"copy-original-url-#{@execution.id}"}
            monospace
            break_all
            copy
          />

          <.details_field
            label="Transformed URL"
            id={"copy-transformed-url-#{@execution.id}"}
            monospace
            break_all
            copy
            copy_value={shown_url(@execution, :transformed_url)}
          >
            <code class={[
              "text-sm break-all",
              if(@execution.transformed_url != @execution.original_url,
                do: "text-blue-600 dark:text-blue-400",
                else: "text-gray-500 dark:text-gray-300 italic"
              )
            ]}>
              {if @execution.transformed_url != @execution.original_url,
                do: shown_url(@execution, :transformed_url),
                else: "No URL transformation"}
            </code>
          </.details_field>

          <.details_collapsible
            :if={@steps != [] or execution_body(@execution) != nil}
            title={"Steps (#{length(@steps)})"}
            id={"steps-#{@execution.id}"}
          >
            <div class="divide-y divide-gray-200 dark:divide-gray-700">
              <.step_outcomes
                id={"steps-#{@execution.id}-list"}
                steps={@steps}
                vars_scope={Map.get(@execution, :tenant_id)}
                settings_tenant_id={Map.get(@execution, :tenant_id)}
                call_links={call_links(@execution, @return_to)}
                call_responses={call_responses(@viewer, @execution)}
              />
              <div :if={execution_body(@execution)} class="pt-2">
                <.body_transformation
                  execution={@execution}
                  details={execution_body(@execution)}
                />
              </div>
            </div>
          </.details_collapsible>
        </.details_section>

        <%!-- Right Column: the execution in collapsible groups, as an
              exchange's details are. Client-side toggles, remembered per
              browser (`RememberCollapse`): the details render inside stream
              rows (Search, the Executions tab) as well as in the modal. --%>
        <.details_section title="Execution Details" id={"execution-details-#{@execution.id}"}>
          <.details_subsection
            title="Summary"
            id={"execution-summary-#{@execution.id}"}
            remember="execution-details-summary"
          >
            <%!-- Error Message --%>
            <.callout
              :if={@execution.error_message}
              kind={:error}
              icon="hero-exclamation-triangle"
            >
              <:title>Execution Error</:title>
              {@execution.error_message}
            </.callout>

            <.details_field label="Status">
              <span
                :if={@execution.conditions_matched}
                class="inline-flex items-center text-sm text-green-700 dark:text-green-400"
              >
                <.icon name="hero-check-circle" class="w-4 h-4 mr-1" /> Conditions Matched
              </span>
              <span
                :if={!@execution.conditions_matched}
                class="inline-flex items-center text-sm text-red-700 dark:text-red-400"
              >
                <.icon name="hero-x-circle" class="w-4 h-4 mr-1" /> No Match
              </span>
            </.details_field>

            <.details_field :if={is_boolean(@execution.success)} label="Result">
              <span
                :if={@execution.success}
                class="inline-flex items-center text-sm text-green-700 dark:text-green-400"
              >
                <.icon name="hero-check-circle" class="w-4 h-4 mr-1" /> Success
              </span>
              <span
                :if={@execution.success == false}
                class="inline-flex items-center text-sm text-red-700 dark:text-red-400"
              >
                <.icon name="hero-x-circle" class="w-4 h-4 mr-1" /> Failed
              </span>
            </.details_field>

            <.details_field
              label={"Executed At (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
              value={FormatHelpers.format_timestamp(@execution.inserted_at, @timezone)}
              monospace
            />

            <.details_field :if={@execution.method} label="Method">
              <.method_badge method={@execution.method} />
            </.details_field>
          </.details_subsection>

          <.details_subsection
            title="Pipeline"
            id={"execution-pipeline-#{@execution.id}"}
            remember="execution-details-pipeline"
          >
            <.details_field :if={loaded?(@execution.pipeline)} label="Pipeline Name">
              <%!-- The pipeline's flow, previewing this exchange (a Workbench
                    tab with the Workbench on). --%>
              <.link
                data-workbench-open={
                  FlowComponents.workbench_key(@execution.pipeline.id, @execution.exchange_id,
                    tab: :executions
                  )
                }
                navigate={
                  FlowComponents.flow_path(@execution.pipeline.id, @execution.exchange_id,
                    tenant_id: @execution.pipeline.tenant_id,
                    tab: :executions
                  )
                }
                class="text-sm font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
                data-no-expand
              >
                {@execution.pipeline.name}
              </.link>
            </.details_field>

            <.details_field
              :if={!loaded?(@execution.pipeline) && DeletedNames.deleted_name(@execution)}
              label="Pipeline Name"
            >
              <span class="text-sm font-medium text-gray-900 dark:text-white">
                {DeletedNames.deleted_name(@execution)}
              </span>
              <span class="ml-1 px-1.5 py-0.5 rounded text-[10px] font-medium bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300">
                deleted
              </span>
            </.details_field>

            <.details_field
              :if={loaded?(@execution.pipeline) && @execution.pipeline.description}
              label="Pipeline Description"
              value={@execution.pipeline.description}
            />

            <.details_field
              :if={execution_revision(@execution)}
              label="Revision"
              value={to_string(execution_revision(@execution))}
              monospace
            />

            <.details_field
              :if={PipelineExecution.draft_run?(@execution)}
              label="Revision"
              value="None: a draft ran"
            />

            <.details_field
              :if={loaded?(@execution.pipeline)}
              label="Priority"
              value={to_string(@execution.pipeline.priority)}
            />

            <.details_field :if={execution_evaluation_mode(@execution)} label="Evaluation Mode">
              <div class="flex items-center gap-2">
                <.execution_mode_badge
                  mode={execution_evaluation_mode(@execution)}
                  version={execution_compiled_version(@execution)}
                  subject="pipeline"
                />
              </div>
            </.details_field>

            <.details_field
              :if={execution_body_index(@execution)}
              label="Body index"
              id={"execution-body-index-#{@execution.id}"}
            >
              <.body_index_sides sides={execution_body_index(@execution)} />
            </.details_field>
          </.details_subsection>

          <%!-- The exchange's caller and plan, copied onto the row; none on
                an execution recorded before they were. The environment it
                ran in, put on by the tab's loader only while licensing
                covers environments. --%>
          <.details_subsection
            :if={
              Map.get(@execution, :client_ref) || Map.get(@execution, :usage_plan_id) ||
                Map.get(@execution, :environment_label)
            }
            title="Client"
            id={"execution-client-#{@execution.id}"}
            remember="execution-details-client"
          >
            <RecordedClientFields.client_fields
              record={@execution}
              id_prefix={"execution-#{@execution.id}"}
            />

            <.details_field :if={Map.get(@execution, :environment_label)} label="Environment">
              <EnvironmentTag.environment_tag
                id={"execution-environment-#{@execution.id}"}
                environment={Map.get(@execution, :environment_label)}
                class="text-sm"
              />
            </.details_field>
          </.details_subsection>

          <%!-- The two timings get their own fields: the total is the whole
                engine window (and matches the monitor's Pipelines badge for this
                exchange); the evaluation time is the matching+transformation
                slice of it. Executions recorded before the breakdown existed
                only have the total. --%>
          <.details_subsection
            title="Timing"
            id={"execution-timing-#{@execution.id}"}
            remember="execution-details-timing"
          >
            <.details_field
              label="Total Pipeline Engine Time"
              value={format_us(@execution.execution_time_us)}
            />

            <.details_field
              :if={execution_evaluation_time_us(@execution)}
              label="Pipeline Evaluation Time"
              value={format_us(execution_evaluation_time_us(@execution))}
            />

            <%!-- This pipeline's steps, every phase: the BEAM's work counter,
                  which does not move with the machine's load. --%>
            <.details_field
              :if={execution_reductions(@execution)}
              label="Step Reductions"
              value={FormatHelpers.format_reductions_exact(execution_reductions(@execution))}
            >
              <span id={"execution-detail-reductions-#{@execution.id}"} class="font-mono text-sm">
                {FormatHelpers.format_reductions_exact(execution_reductions(@execution))}<.outside_mark
                  :if={execution_outside_title(@execution)}
                  title={execution_outside_title(@execution)}
                />
              </span>
            </.details_field>
          </.details_subsection>

          <.details_subsection
            title="Identifiers"
            id={"execution-ids-#{@execution.id}"}
            remember="execution-details-ids"
          >
            <.details_field
              label="Execution ID"
              value={@execution.id}
              id={"copy-execution-id-#{@execution.id}"}
              monospace
              copy
            />

            <.details_field
              :if={@execution.exchange_id}
              label="Exchange ID"
              value={@execution.exchange_id}
              id={"copy-exchange-id-#{@execution.id}"}
              monospace
              copy
            />

            <.details_field
              :if={@execution.request_id}
              label="Request ID"
              value={@execution.request_id}
              id={"copy-request-id-#{@execution.id}"}
              monospace
              copy
            />
          </.details_subsection>
        </.details_section>
      </.details_grid>

      <.execution_actions
        :if={@show_action_buttons}
        execution={@execution}
        return_to={@return_to}
      />
    </div>
    """
  end

  @doc """
  An execution's steps as a section of their own: each step with its
  outcome in every phase (`step_outcomes/1`), then what the body
  transformations did. The modal and the Executions tab's expanded row
  draw it in their right column, above what changed.
  """
  attr :execution, :map, required: true
  attr :return_to, :string, default: nil

  attr :viewer, :any,
    default: nil,
    doc:
      "the signed-in user: with one, each call a step made gets a toggle that reads its response from the call's exchange as that user (`CallResponse`); none without"

  def steps_section(assigns) do
    assigns = assign(assigns, :steps, steps_with_body_outcomes(assigns.execution))

    ~H"""
    <.details_section title={steps_title(@execution, @steps)} id={"steps-#{@execution.id}"}>
      <.execution_stop id={"steps-#{@execution.id}-stop"} execution={@execution} />
      <p
        :if={@steps == [] and execution_body(@execution) == nil}
        class="text-sm text-gray-500 dark:text-gray-300"
      >
        No steps recorded.
      </p>
      <div class="divide-y divide-gray-200 dark:divide-gray-700">
        <.step_outcomes
          id={"steps-#{@execution.id}-list"}
          steps={@steps}
          vars_scope={Map.get(@execution, :tenant_id)}
          settings_tenant_id={Map.get(@execution, :tenant_id)}
          call_links={call_links(@execution, @return_to)}
          call_responses={call_responses(@viewer, @execution)}
        />
        <div :if={execution_body(@execution)} class="pt-2">
          <.body_transformation
            execution={@execution}
            details={execution_body(@execution)}
          />
        </div>
      </div>
    </.details_section>
    """
  end

  @doc """
  How the exchange's steps ended, from an execution's summary (format 2,
  `Pipelines.Engine`): the step that answered it (`answered_by`), the error
  no try caught (`error`: its type, message, step and `cause`), every
  pipeline whose On error was tried (`handlers`, in order) and the one
  that answered (`handled_by`), or that none did. Nothing for an exchange
  whose steps went on. Pipelines are named by `names` (id => name), else by
  id, or as "this pipeline" when it is the execution's own and `own` is
  set. No icon: it renders in stream rows.
  """
  attr :id, :string, required: true
  attr :execution, :map, required: true
  attr :names, :map, default: %{}, doc: "pipeline id => name"

  attr :own, :boolean,
    default: true,
    doc:
      "the lines read from the execution's own pipeline (\"this pipeline\"); off where they speak for the whole cascade (the modal's header)"

  def execution_stop(assigns) do
    own_id =
      if assigns.own, do: to_string(Map.get(assigns.execution, :pipeline_id) || ""), else: ""

    names = assigns.names

    answered = execution_context(assigns.execution, :answered_by)
    error = execution_context(assigns.execution, :error)
    handled = execution_context(assigns.execution, :handled_by)
    handlers = List.wrap(execution_context(assigns.execution, :handlers))

    lines =
      [
        answered_line(answered, own_id, names),
        error_line(error),
        handlers_line(handlers, own_id, names),
        handled_line(handled, handlers, own_id, names)
      ]
      |> Enum.reject(&is_nil/1)

    assigns = assign(assigns, :lines, lines)

    ~H"""
    <ul :if={@lines != []} id={@id} class="mb-2 space-y-0.5 text-xs">
      <li
        :for={{kind, text} <- @lines}
        data-stop={kind}
        class={
          if kind == :error,
            do: "text-red-700 dark:text-red-400 break-all",
            else: "text-gray-700 dark:text-gray-300"
        }
      >
        {text}
      </li>
    </ul>
    """
  end

  defp answered_line(%{} = by, own_id, names) do
    step = detail(by, :step_id)
    pipeline = detail(by, :pipeline_id)

    {:answered,
     "Answered by #{if step, do: "step #{step}", else: "a step"}" <>
       if(pipeline && to_string(pipeline) != own_id,
         do: " of #{stop_pipeline_name(pipeline, own_id, names)}",
         else: ""
       )}
  end

  defp answered_line(_answered, _own_id, _names), do: nil

  defp error_line(%{} = error) do
    step = detail(error, :step_id)
    status = detail(error, :status)

    {:error,
     "Error #{detail(error, :type) || "failed"}: #{detail(error, :message)}" <>
       if(step, do: " (step #{step})", else: "") <>
       if(status, do: ", status #{status}", else: "") <>
       cause_text(detail(error, :cause))}
  end

  defp error_line(_error), do: nil

  # The error an On error step raised while handling another: the first
  # one, which the handler was given.
  defp cause_text(%{} = cause) do
    step = detail(cause, :step_id)

    "; while handling #{detail(cause, :type) || "an error"}: #{detail(cause, :message)}" <>
      if(step, do: " (step #{step})", else: "")
  end

  defp cause_text(_cause), do: ""

  # Every pipeline whose On error ran, in order.
  defp handlers_line([], _own_id, _names), do: nil

  defp handlers_line(handlers, own_id, names),
    do:
      {:handlers,
       "On error tried: " <> Enum.map_join(handlers, ", ", &stop_pipeline_name(&1, own_id, names))}

  # The On error that answered, or that none did once some were tried.
  defp handled_line(nil, [], _own_id, _names), do: nil
  defp handled_line(nil, _handlers, _own_id, _names), do: {:handled, "No On error answered"}

  defp handled_line(handled, _handlers, own_id, names),
    do: {:handled, "Answered by the On error of #{stop_pipeline_name(handled, own_id, names)}"}

  defp stop_pipeline_name(id, own_id, names) do
    cond do
      to_string(id) == own_id -> "this pipeline"
      name = Map.get(names, to_string(id)) -> name
      true -> "pipeline #{id}"
    end
  end

  @doc """
  An expanded row of the Executions tab, laid out like the Pipeline
  Executions modal (`pipeline_executions_modal_body/1`): the execution's
  details on the left, the pipeline's steps and what the pipelines changed
  on the exchange (`ExchangeChanges.changes/1`) on the right, stacked below
  `xl`; the View Exchange / View pipeline actions under both.
  """
  attr :execution, :map, required: true
  attr :changes, :map, default: nil, doc: "`ExchangeChanges.t()`, nil while not read"
  attr :timezone, :string, default: "UTC"
  attr :return_to, :string, default: nil

  attr :viewer, :any,
    default: nil,
    doc:
      "the signed-in user: with one, each call a step made gets a toggle that reads its response from the call's exchange as that user (`CallResponse`); none without"

  def pipeline_execution_row_details(assigns) do
    ~H"""
    <div id={"pipeline-execution-row-#{@execution.id}"}>
      <div class="grid grid-cols-1 xl:grid-cols-2 gap-6">
        <div class="min-w-0">
          <.pipeline_execution_details
            execution={@execution}
            timezone={@timezone}
            return_to={@return_to}
            show_action_buttons={false}
            url_transformation={false}
            show_steps={false}
            stacked
            viewer={@viewer}
          />
        </div>
        <div class="min-w-0 space-y-6">
          <.consumed_message
            :if={PipelineExecution.consumed(@execution)}
            execution={@execution}
          />
          <.steps_section execution={@execution} return_to={@return_to} viewer={@viewer} />
          <ExchangeChanges.changes
            :if={@changes}
            id={"pipeline-changes-#{@execution.id}"}
            changes={@changes}
          />
        </div>
      </div>
      <.execution_actions execution={@execution} return_to={@return_to} />
    </div>
    """
  end

  # A source trigger's run of one message (`PipelineExecution.consumed/1`).
  defp consumed_title(execution) do
    %{message_id: id, receive_count: count} = PipelineExecution.consumed(execution)
    "The run of message #{id || "?"}" <> delivery_text(count)
  end

  defp delivery_text(count) when is_integer(count), do: ", delivery #{count}"
  defp delivery_text(_count), do: ""

  attr :execution, :map, required: true

  # The message a source trigger's run took and the verdict its recorded
  # status gives (`Triggers.Verdict.kind/1`, the rule the runner settles
  # by). Rendered inside a stream row: literal pills, not <.alternera_badge>.
  defp consumed_message(assigns) do
    consumed = PipelineExecution.consumed(assigns.execution)
    status = Map.get(assigns.execution, :status_code)

    assigns =
      assign(assigns,
        consumed: consumed,
        status: status,
        verdict: Verdict.kind(status)
      )

    ~H"""
    <div id={"pipeline-execution-consumed-#{@execution.id}"} class="space-y-2">
      <h2 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Message</h2>
      <.alternera_detail_list layout="rows" size="xs">
        <:item label="Message id" class="font-mono break-all">{@consumed.message_id}</:item>
        <:item :if={is_integer(@consumed.receive_count)} label="Delivery">
          {@consumed.receive_count}
        </:item>
        <:item label="Verdict">
          <span
            id={"pipeline-execution-verdict-#{@execution.id}"}
            data-verdict={@verdict}
            class={["alternera-pill", verdict_class(@verdict)]}
          >
            {verdict_text(@verdict)}
          </span>
          <span class="ml-1 text-gray-500 dark:text-gray-300">
            {verdict_reason(@verdict, @status)}
          </span>
        </:item>
      </.alternera_detail_list>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        The verdict follows from the recorded status. The trigger's last runs say how long a retried message waits and whether the queue took the verdict.
      </p>
    </div>
    """
  end

  defp verdict_class(verdict), do: "alternera-pill-" <> verdict_colour(verdict)

  @doc """
  The badge colour of a consumed message's verdict (`Verdict.kind/1`),
  shared with the flow's executions list: sky for an ack, orange for a
  reject, amber for a retry, always beside `verdict_text/1`.
  """
  @spec verdict_colour(Verdict.kind()) :: String.t()
  def verdict_colour(:ack), do: "sky"
  def verdict_colour(:retry), do: "amber"
  def verdict_colour(:reject), do: "orange"

  @doc "A consumed message's verdict in words (`Verdict.kind/1`)."
  @spec verdict_text(Verdict.kind()) :: String.t()
  def verdict_text(:ack), do: "Acked"
  def verdict_text(:retry), do: "Retried"
  def verdict_text(:reject), do: "Rejected"

  defp verdict_reason(_verdict, nil), do: "no answer"
  defp verdict_reason(_verdict, status), do: "status #{status}"

  # An inline Async scope's run (`PipelineExecution.async_by/1`): the step
  # whose run it is and the exchange that started it.
  defp async_run_title(execution) do
    if PipelineExecution.async_run?(execution),
      do: "The run of Async step #{PipelineExecution.async_field(execution, :step_id) || "?"}"
  end

  defp starting_exchange_id(execution),
    do: PipelineExecution.async_field(execution, :exchange_id)

  # View Exchange / View pipeline. Rendered inside the Executions tab's
  # stream rows, so the icons are literal spans rather than <.icon> (see
  # CLAUDE.md's stream carve-out).
  attr :execution, :map, required: true
  attr :return_to, :string, default: nil

  defp execution_actions(assigns) do
    ~H"""
    <div
      :if={loaded?(@execution.pipeline) || @execution.exchange_id}
      id={"pipeline-execution-actions-#{@execution.id}"}
      class="mt-4 pt-4 border-t border-gray-200 dark:border-gray-700 flex items-center gap-3"
    >
      <.link
        :if={@execution.exchange_id}
        navigate={"/search?exchange_id=#{@execution.exchange_id}"}
        data-workbench-open={"exchange:#{@execution.exchange_id}"}
        data-no-expand
        class="alternera-btn alternera-btn-outline"
      >
        <span class="hero-arrow-top-right-on-square w-4 h-4 mr-2" /> View Exchange
      </.link>
      <%!-- An inline Async scope's run: the exchange whose step started it. --%>
      <.link
        :if={starting_exchange_id(@execution)}
        id={"pipeline-execution-started-by-#{@execution.id}"}
        navigate={"/search?exchange_id=#{starting_exchange_id(@execution)}"}
        data-workbench-open={"exchange:#{starting_exchange_id(@execution)}"}
        data-no-expand
        title={async_run_title(@execution)}
        class="alternera-btn alternera-btn-outline"
      >
        <span class="hero-arrow-uturn-left w-4 h-4 mr-2" /> Starting exchange
      </.link>
      <.link
        :if={loaded?(@execution.pipeline)}
        navigate={
          FlowComponents.flow_path(@execution.pipeline.id, @execution.exchange_id,
            tenant_id: @execution.pipeline.tenant_id,
            tab: :executions
          )
        }
        data-workbench-open={
          FlowComponents.workbench_key(@execution.pipeline.id, @execution.exchange_id,
            tab: :executions
          )
        }
        data-no-expand
        class="alternera-btn alternera-btn-outline"
      >
        <span class="hero-rectangle-group w-4 h-4 mr-2" /> View pipeline
      </.link>
      <.save_test_button execution={@execution} class="alternera-btn alternera-btn-outline">
        <span class="hero-document-plus w-4 h-4 mr-2" /> Save as test
      </.save_test_button>
    </div>
    """
  end

  @doc """
  **Save as test** of an execution: a test of its pipeline from its
  exchange, answered by `Live.Hooks.SaveExecutionTestHook` in whatever
  LiveView draws it (the button sends its event untargeted). Not for an
  execution with no exchange, or whose pipeline is not loaded (deleted
  since). Its look is the caller's (`class`, the inner block): it sits in
  stream rows, where the icon is a literal span (see CLAUDE.md's stream
  carve-out). While the save runs (two test runs) a spinner takes the
  icon's place (`alternera-busy`).
  """
  attr :execution, :map, required: true
  attr :id, :string, default: nil
  attr :class, :string, required: true
  slot :inner_block, required: true

  def save_test_button(assigns) do
    ~H"""
    <button
      :if={@execution.exchange_id && loaded?(@execution.pipeline)}
      type="button"
      id={@id || "pipeline-execution-save-test-#{@execution.id}"}
      phx-click={SaveExecutionTestHook.event()}
      phx-value-exchange={@execution.exchange_id}
      phx-value-pipeline={@execution.pipeline.id}
      phx-value-tenant={Map.get(@execution, :tenant_id) || @execution.pipeline.tenant_id}
      title="Make a test of this pipeline from this execution's exchange"
      data-no-expand
      class={["alternera-busy", @class]}
    >
      <%!-- A literal span rather than <.icon>: this sits in stream rows. --%>
      <span
        class="alternera-busy-spinner hero-arrow-path w-3.5 h-3.5 mr-1 animate-spin"
        aria-hidden="true"
      />
      {render_slot(@inner_block)}
    </button>
    """
  end

  @doc """
  The body of the Pipeline Executions modal, opened from an exchange (the
  monitor and the Search page).

  The executions are the pipelines of one cascade in chain order
  (`Alternera.Pipelines.ExchangeExecutions.in_chain_order/1`), and each one after the first ran
  inside the one before it, through its Continue. So they nest: a card per
  pipeline holds its Before and Implementation steps, then the next
  pipeline's card, then its After steps, which ran on the response on its
  way back out. What the exchange shares (method, times, ids, how its steps
  ended) is said once above the cards. A card's step sections are folded
  except on the innermost card, where the response came from, on the card
  that answered and wherever a step failed. What the pipelines changed
  (`ExchangeChanges.changes/1`) sits beside the cards from `xl`, below
  them under it.
  """
  attr :executions, :list, required: true
  attr :changes, :map, default: nil, doc: "`ExchangeChanges.from_read/4`'s answer"
  attr :timezone, :string, default: "UTC"
  attr :return_to, :string, default: nil

  attr :id_prefix, :string,
    default: "",
    doc: """
    Put before every DOM id, for a copy beside the page's own (the
    Workbench's Pipeline Executions tab, `wb-`): duplicate ids break the
    copy buttons and the `JS` toggles that address them.
    """

  attr :viewer, :any,
    default: nil,
    doc:
      "the signed-in user: with one, each call a step made gets a toggle that reads its response from the call's exchange as that user (`CallResponse`); none without"

  def pipeline_executions_modal_body(assigns) do
    first = List.first(assigns.executions)

    assigns =
      assigns
      |> assign(:first, first)
      |> assign(:names, cascade_names(assigns.executions))
      |> assign(:answered_id, first && answering_pipeline_id(first))
      |> assign(:reductions, cascade_reductions(assigns.executions))
      |> assign(:outside_title, cascade_outside_title(assigns.executions))

    ~H"""
    <p :if={@executions == []} class="text-sm text-gray-500 dark:text-gray-300">
      No pipeline executions found for this exchange.
    </p>
    <div
      :if={@executions != []}
      id={"#{@id_prefix}pipeline-executions-modal-content"}
      class="space-y-4"
    >
      <.cascade_header
        execution={@first}
        names={@names}
        timezone={@timezone}
        reductions={@reductions}
        outside_title={@outside_title}
        id_prefix={@id_prefix}
      />
      <div class="grid grid-cols-1 xl:grid-cols-2 gap-6">
        <div id={"#{@id_prefix}pipeline-executions-cascade"} class="min-w-0">
          <.cascade_card
            executions={@executions}
            answered_id={@answered_id}
            return_to={@return_to}
            id_prefix={@id_prefix}
            viewer={@viewer}
          />
        </div>
        <div class="min-w-0">
          <ExchangeChanges.changes
            :if={@changes}
            id={"#{@id_prefix}pipeline-changes"}
            changes={@changes}
          />
        </div>
      </div>
    </div>
    """
  end

  # Search on the execution's exchange, in the execution's tenant.
  defp exchange_search_href(execution) do
    query =
      %{"exchange_id" => execution.exchange_id, "tenant_id" => Map.get(execution, :tenant_id)}
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> URI.encode_query()

    "/search?" <> query
  end

  @doc """
  The execution whose pipeline the modal's View pipeline opens: the
  innermost pipeline of the cascade that still exists, the one that most
  often made the response. nil when none does.
  """
  def edit_target_execution(executions) when is_list(executions) do
    executions
    |> Enum.filter(&loaded?(Map.get(&1, :pipeline)))
    |> List.last()
  end

  # What every execution of a cascade shares, said once.
  attr :execution, :map, required: true
  attr :names, :map, required: true
  attr :timezone, :string, required: true

  attr :reductions, :integer,
    default: nil,
    doc: "every execution's steps' reductions (`cascade_reductions/1`)"

  attr :outside_title, :string,
    default: nil,
    doc: "the mark's title when the steps ran work outside the BEAM (`cascade_outside_title/1`)"

  attr :id_prefix, :string, default: ""

  defp cascade_header(assigns) do
    ~H"""
    <div
      id={"#{@id_prefix}pipeline-executions-header"}
      class="pb-4 border-b border-gray-200 dark:border-gray-700 space-y-2"
    >
      <div class="flex flex-wrap items-center gap-x-6 gap-y-2 text-sm text-gray-700 dark:text-gray-300">
        <.method_badge :if={@execution.method} method={@execution.method} />
        <span>
          <span class="text-gray-500 dark:text-gray-400">Executed</span>
          <span class="font-mono">
            {FormatHelpers.format_timestamp(@execution.inserted_at, @timezone)} {FormatHelpers.timezone_abbreviation_at(
              @execution.inserted_at,
              @timezone
            )}
          </span>
        </span>
        <span>
          <span class="text-gray-500 dark:text-gray-400">Engine</span>
          <span class="font-mono">
            {format_us(@execution.execution_time_us)}
          </span>
          <span
            :if={execution_evaluation_time_us(@execution)}
            class="text-gray-500 dark:text-gray-400"
          >
            (evaluation {format_us(execution_evaluation_time_us(@execution))})
          </span>
        </span>
        <span
          :if={@reductions}
          id={"#{@id_prefix}pipeline-executions-header-reductions"}
          title="The reductions every pipeline's steps spent on this exchange, every phase's (the BEAM's work counter)"
        >
          <span class="text-gray-500 dark:text-gray-400">Reductions</span>
          <span class="font-mono">{FormatHelpers.format_reductions_exact(@reductions)}</span><.outside_mark
            :if={@outside_title}
            id={"#{@id_prefix}pipeline-executions-header-outside"}
            title={@outside_title}
          />
        </span>
        <.execution_mode_badge
          :if={execution_evaluation_mode(@execution)}
          mode={execution_evaluation_mode(@execution)}
          version={execution_compiled_version(@execution)}
          subject="pipeline"
        />
        <span
          :if={execution_body_index(@execution)}
          id={"#{@id_prefix}pipeline-executions-header-body-index"}
          title="When each body's JSON index was set to be built, and whether one was (the pipelines' Request and Response body index)"
          class="inline-flex items-center gap-1"
        >
          <span class="text-gray-500 dark:text-gray-400">Body index</span>
          <.body_index_sides sides={execution_body_index(@execution)} />
        </span>
      </div>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-x-6">
        <%!-- Show: with the Workbench on, the exchange opens as a tab
             (`data-workbench-open`); without it, Search on the exchange. --%>
        <.details_field
          :if={@execution.exchange_id}
          label="Exchange ID"
          value={@execution.exchange_id}
          id={"#{@id_prefix}pipeline-executions-exchange-id"}
          monospace
          copy
        >
          <p class="text-sm text-gray-600 dark:text-gray-300 font-mono">{@execution.exchange_id}</p>
          <.link
            id={"#{@id_prefix}pipeline-executions-exchange-show"}
            navigate={exchange_search_href(@execution)}
            data-workbench-open={"exchange:#{@execution.exchange_id}"}
            title="Show this exchange"
            class="alternera-btn alternera-btn-outline alternera-btn-xs shrink-0"
          >
            Show
          </.link>
        </.details_field>
        <.details_field
          :if={@execution.request_id}
          label="Request ID"
          value={@execution.request_id}
          id={"#{@id_prefix}pipeline-executions-request-id"}
          monospace
          copy
        />
      </div>
      <.execution_stop
        id={"#{@id_prefix}pipeline-executions-stop"}
        execution={@execution}
        names={@names}
        own={false}
      />
    </div>
    """
  end

  # One pipeline of the cascade, holding the rest of it between its
  # request-side and response-side steps. The chevron beside its name
  # collapses the card to its header: its own steps and details hide, the
  # inner pipelines stay, so an outer pipeline can be put out of the way
  # of the one being read. The state is the browser's (`JS`), kept across
  # re-renders.
  attr :executions, :list, required: true, doc: "this pipeline's execution, then the inner ones"
  attr :answered_id, :string, default: nil
  attr :return_to, :string, default: nil
  attr :id_prefix, :string, default: ""
  attr :viewer, :any, default: nil

  defp cascade_card(assigns) do
    [execution | inner] = assigns.executions
    steps = steps_with_body_outcomes(execution)

    answered? =
      assigns.answered_id != nil and assigns.answered_id == to_string(execution.pipeline_id)

    innermost? = inner == []
    {outer_groups, back_groups} = card_groups(steps)

    assigns =
      assign(assigns,
        execution: execution,
        inner: inner,
        answered?: answered?,
        innermost?: innermost?,
        unfold?: innermost? or answered?,
        dom: "#{assigns.id_prefix}pipeline-execution-card-#{execution.id}",
        outer_groups: outer_groups,
        back_groups: back_groups,
        step_count: length(steps)
      )

    ~H"""
    <section
      id={@dom}
      data-pipeline-card
      data-pipeline-id={@execution.pipeline_id}
      data-answered={to_string(@answered?)}
      data-innermost={to_string(@innermost?)}
      class={[
        "rounded-lg border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900/60 p-3 space-y-2",
        @answered? && "border-l-4 border-l-green-500"
      ]}
    >
      <header class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          id={"#{@dom}-toggle"}
          aria-expanded="true"
          aria-controls={"#{@dom}-request #{@dom}-response"}
          title="Collapse or expand this pipeline's own steps"
          phx-click={
            JS.toggle(to: "##{@dom}-request")
            |> JS.toggle(to: "##{@dom}-response")
            |> JS.toggle_attribute({"data-open", "true"}, to: "##{@dom}-chevron")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class="inline-flex items-center gap-1 text-left rounded hover:bg-gray-100 dark:hover:bg-gray-800 -ml-1 px-1"
        >
          <.disclosure_chevron
            id={"#{@dom}-chevron"}
            open
            spin={false}
            class="text-gray-500 dark:text-gray-400"
          />
          <h3 class="text-sm font-semibold text-gray-900 dark:text-white">
            {get_pipeline_name(@execution)}
          </h3>
        </button>
        <span
          :if={loaded?(@execution.pipeline)}
          title="Priority"
          class="alternera-pill alternera-pill-gray font-mono"
        >
          prio {@execution.pipeline.priority}
        </span>
        <span
          :if={execution_revision(@execution)}
          data-revision-badge
          title="The revision of the pipeline that ran"
          class="alternera-pill alternera-pill-gray font-mono"
        >
          rev {execution_revision(@execution)}
        </span>
        <span
          :if={PipelineExecution.draft_run?(@execution)}
          data-draft-badge
          title="A draft of the pipeline ran, asked for with Send request or an Alternera-Draft header"
          class="alternera-pill alternera-pill-gray"
        >
          Draft
        </span>
        <span
          :if={@answered?}
          data-answered-badge
          class="alternera-pill alternera-pill-green"
        >
          answered
        </span>
        <span
          :if={@execution.success == false}
          class="alternera-pill alternera-pill-red"
        >
          failed
        </span>
        <span class="text-xs text-gray-500 dark:text-gray-400">
          {@step_count} {if @step_count == 1, do: "step", else: "steps"}
        </span>
        <span
          :if={execution_reductions(@execution)}
          id={"#{@dom}-reductions"}
          data-execution-reductions
          title={"#{FormatHelpers.format_reductions_exact(execution_reductions(@execution))} reductions in this pipeline's own steps, every phase's"}
          class="text-xs font-mono text-gray-500 dark:text-gray-400"
        >
          {FormatHelpers.format_reductions(execution_reductions(@execution))} red<.outside_mark
            :if={execution_outside_title(@execution)}
            id={"#{@dom}-outside"}
            title={execution_outside_title(@execution)}
          />
        </span>
        <span class="ml-auto inline-flex items-center gap-1">
          <.save_test_button
            execution={@execution}
            id={"#{@dom}-save-test"}
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon name="hero-document-plus" class="w-3.5 h-3.5 mr-1" /> Save as test
          </.save_test_button>
          <%!-- The pipeline: its flow, where it is edited, previewing this
             exchange; a Workbench tab with the Workbench on
             (`Workbench.PipelineFlowItem`), the flow page without. --%>
          <.link
            :if={loaded?(@execution.pipeline)}
            id={"#{@dom}-pipeline"}
            data-workbench-open={
              FlowComponents.workbench_key(@execution.pipeline.id, @execution.exchange_id,
                tab: :executions
              )
            }
            navigate={
              FlowComponents.flow_path(@execution.pipeline.id, @execution.exchange_id,
                tenant_id: @execution.pipeline.tenant_id,
                tab: :executions
              )
            }
            title="The pipeline, previewing this exchange"
            aria-label={"Pipeline #{@execution.pipeline.name}"}
            class="inline-flex items-center gap-1 px-2 py-1 text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300 rounded hover:bg-gray-100 dark:hover:bg-gray-800"
          >
            <.icon name="hero-rectangle-group" class="w-3.5 h-3.5" /> Pipeline
          </.link>
        </span>
      </header>

      <div id={"#{@dom}-request"} class="space-y-2">
        <.callout :if={@execution.error_message} kind={:error} icon="hero-exclamation-triangle">
          <:title>Execution Error</:title>
          {@execution.error_message}
        </.callout>

        <p :if={@step_count == 0} class="text-xs text-gray-500 dark:text-gray-300">
          No steps recorded.
        </p>

        <.card_step_group
          :for={group <- @outer_groups}
          execution={@execution}
          return_to={@return_to}
          id_prefix={@id_prefix}
          viewer={@viewer}
          group={group}
          open={@unfold? or group_failed?(group)}
        />
      </div>

      <div
        :if={@inner != []}
        data-inner-pipelines
        class="pl-3 border-l-2 border-gray-200 dark:border-gray-700"
      >
        <.cascade_card
          executions={@inner}
          answered_id={@answered_id}
          return_to={@return_to}
          id_prefix={@id_prefix}
          viewer={@viewer}
        />
      </div>

      <div id={"#{@dom}-response"} class="space-y-2">
        <.card_step_group
          :for={group <- @back_groups}
          execution={@execution}
          return_to={@return_to}
          id_prefix={@id_prefix}
          viewer={@viewer}
          group={group}
          open={@unfold? or group_failed?(group) or group.key == "on_error"}
        />

        <div :if={execution_body(@execution)} class="pt-1">
          <.body_transformation
            execution={@execution}
            details={execution_body(@execution)}
            id_prefix={@id_prefix}
          />
        </div>

        <details
          id={"#{@dom}-details"}
          phx-mounted={JS.ignore_attributes(["open"])}
          class="text-xs"
        >
          <summary class="cursor-pointer select-none text-gray-500 hover:text-gray-800 dark:text-gray-400 dark:hover:text-gray-200">
            Details
          </summary>
          <div class="mt-2 space-y-2">
            <.details_field
              :if={loaded?(@execution.pipeline) && @execution.pipeline.description}
              label="Pipeline Description"
              value={@execution.pipeline.description}
            />
            <.details_field
              label="Execution ID"
              value={@execution.id}
              id={"#{@id_prefix}copy-execution-id-#{@execution.id}"}
              monospace
              copy
            />
            <.details_field
              :if={@execution.pipeline_id}
              label="Pipeline ID"
              value={to_string(@execution.pipeline_id)}
              id={"#{@id_prefix}copy-pipeline-id-#{@execution.id}"}
              monospace
              copy
            />
          </div>
        </details>
      </div>
    </section>
    """
  end

  # One section of a card's steps, folded under its name and step ids.
  attr :execution, :map, required: true
  attr :return_to, :string, default: nil
  attr :group, :map, required: true
  attr :open, :boolean, default: false
  attr :id_prefix, :string, default: ""
  attr :viewer, :any, default: nil

  defp card_step_group(assigns) do
    dom =
      case assigns.group.key do
        nil -> "#{assigns.id_prefix}steps-#{assigns.execution.id}"
        key -> "#{assigns.id_prefix}steps-#{assigns.execution.id}-#{key}"
      end

    assigns = assign(assigns, :dom, dom)

    ~H"""
    <details
      id={@dom}
      data-section={@group.key}
      open={@open}
      phx-mounted={JS.ignore_attributes(["open"])}
    >
      <summary class="cursor-pointer select-none text-xs text-gray-600 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white">
        <span class="font-medium uppercase tracking-wide">{@group.label}</span>
        <span class="ml-1 text-gray-500 dark:text-gray-400">
          ({length(@group.steps)}) {group_names(@group.steps)}
        </span>
      </summary>
      <div class="mt-2 pl-2">
        <.step_outcomes
          id={"#{@dom}-list"}
          steps={@group.steps}
          vars_scope={Map.get(@execution, :tenant_id)}
          settings_tenant_id={Map.get(@execution, :tenant_id)}
          call_links={call_links(@execution, @return_to)}
          call_responses={call_responses(@viewer, @execution)}
        />
      </div>
    </details>
    """
  end

  @card_sections [
    {"before", "Before"},
    {"implementation", "Implementation"},
    {"after", "After"},
    {"on_error", "On error"}
  ]

  # A card's steps by section: the request side (Before, Implementation),
  # drawn above the inner pipelines, and the response side (After, On
  # error), below them. A record from before the sections names
  # `on_receive` and `on_send`, which ran in the same places; one whose
  # steps name no section at all is one list above the inner pipelines.
  defp card_groups(steps) do
    if Enum.any?(steps, &card_section/1) do
      by_section = Enum.group_by(steps, &(card_section(&1) || "before"))

      groups =
        for {key, label} <- @card_sections,
            list = Map.get(by_section, key, []),
            list != [],
            do: %{key: key, label: label, steps: list}

      Enum.split_with(groups, &(&1.key in ["before", "implementation"]))
    else
      {if(steps == [], do: [], else: [%{key: nil, label: "Steps", steps: steps}]), []}
    end
  end

  defp card_section(step) when is_map(step) do
    case section_of(detail(step, :path)) do
      section when section in ["before", "on_receive"] -> "before"
      "implementation" -> "implementation"
      section when section in ["after", "on_send"] -> "after"
      "on_error" -> "on_error"
      _other -> nil
    end
  end

  defp card_section(_step), do: nil

  defp group_failed?(group),
    do: Enum.any?(group.steps, &(is_map(&1) and to_string(detail(&1, :outcome)) == "failed"))

  # The steps' ids (or plugin names), so a folded section still says what
  # is in it.
  defp group_names(steps) do
    steps
    |> Enum.filter(&is_map/1)
    |> Enum.map(&(step_id(detail(&1, :id)) || detail(&1, :plugin)))
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(", ", &to_string/1)
  end

  # The pipeline that answered the exchange: the On error that answered,
  # else the step's pipeline (`answered_by`). Every execution of a cascade
  # records the same.
  defp answering_pipeline_id(execution) do
    case execution_context(execution, :handled_by) ||
           (execution_context(execution, :answered_by) &&
              detail(execution_context(execution, :answered_by), :pipeline_id)) do
      nil -> nil
      id -> to_string(id)
    end
  end

  # Pipeline id => name, for the lines that name a pipeline of the cascade.
  defp cascade_names(executions) do
    executions
    |> Enum.filter(&Map.get(&1, :pipeline_id))
    |> Map.new(&{to_string(&1.pipeline_id), get_pipeline_name(&1)})
  end

  # Helper functions

  defp get_pipeline_name(execution) do
    cond do
      loaded?(Map.get(execution, :pipeline)) &&
        is_binary(execution.pipeline.name) &&
          execution.pipeline.name != "" ->
        execution.pipeline.name

      name = DeletedNames.deleted_name(execution) ->
        "#{name} (deleted)"

      is_binary(Map.get(execution, :pipeline_id)) ->
        "Pipeline #{String.slice(execution.pipeline_id, 0, 8)}..."

      true ->
        "Unknown Pipeline"
    end
  end

  @doc """
  The Search page's Pipeline Executions type with the Executions tab's
  filters and time range: Pipeline Name, Host, Path, Exchange ID and Status
  map onto Pipeline, Host, URL, Exchange ID and Outcome, and the range (its
  ‹ › anchor or custom dates) comes along. Search runs it on arrival.
  """
  @spec executions_search_path(map()) :: String.t()
  def executions_search_path(assigns) do
    filters = Map.get(assigns, :pipelines_filters) || %{}
    time_range = Map.get(assigns, :time_range)
    custom? = time_range in [:custom, "custom"]

    outcome =
      case filters["status"] do
        "success" -> "succeeded"
        "error" -> "failed"
        _ -> nil
      end

    params =
      [
        search_type: "pipeline_executions",
        # Lands on results, filters or none (`SearchLive`'s `run`).
        run: "true",
        pipeline: filters["pipeline_name"],
        host: filters["host"],
        url: filters["path"],
        exchange: filters["exchange_id"],
        outcome: outcome,
        time_range: time_range && to_string(time_range),
        time_at: AlterneraWeb.Periods.to_param(Map.get(assigns, :time_anchor)),
        date_from: if(custom?, do: Map.get(assigns, :date_from)),
        date_to: if(custom?, do: Map.get(assigns, :date_to))
      ]
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

    "/search?" <> URI.encode_query(params)
  end

  defp get_host_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) -> host
      _ -> "unknown"
    end
  end

  defp get_host_from_url(_), do: "unknown"

  defp get_path_from_url(url) when is_binary(url) do
    %URI{path: path, query: query} = URI.parse(url)
    full_path = path || "/"
    if query, do: "#{full_path}?#{query}", else: full_path
  end

  defp get_path_from_url(_), do: "/"

  @doc """
  An execution's URL (`field`: `:original_url` or `:transformed_url`) as
  shown: redacted and masked by its tenant's lists for every viewer, one
  `MaskingAccess` lets see unmasked values too (the exchange view has the
  eye that reveals a value).
  """
  @spec shown_url(map(), :original_url | :transformed_url) :: String.t() | nil
  def shown_url(execution, field) do
    tenant_id = Map.get(execution, :tenant_id)

    case Map.get(execution, field) do
      url when is_binary(url) and is_binary(tenant_id) ->
        to_string(DataMasker.shown_url(url, tenant_id, tenant_id))

      other ->
        other
    end
  end

  # What a pipeline's body transformations did on each side
  # (`Streaming.BodyRewrite.record_outcome/3`): applied, unchanged or skipped,
  # why, and the actions that were skipped. The side and detail keys are
  # strings after the JSONB round trip and atoms on a live broadcast. The
  # bodies themselves, before and after, are in the Changes view beside it.
  attr :execution, :map, required: true
  attr :details, :map, required: true
  attr :id_prefix, :string, default: ""

  defp body_transformation(assigns) do
    sides =
      for side <- [:request, :response],
          outcome = side_outcome(assigns.details, side),
          outcome != nil,
          do: {side, outcome}

    assigns =
      assigns
      |> assign(:sides, sides)
      |> assign(:dom_id, "#{assigns.id_prefix}body-transformation-#{assigns.execution.id}")

    ~H"""
    <div id={@dom_id}>
      <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">body</span>
      <div class="mt-1 space-y-2">
        <div :for={{side, outcome} <- @sides} id={"#{@dom_id}-#{side}"} class="space-y-1">
          <div class="text-sm">
            <span class="text-gray-700 dark:text-gray-300 capitalize">{side}:</span>
            <span class={["ml-1 font-medium", body_status_class(outcome.status)]}>
              {outcome.status}
            </span>
            <span :if={outcome.reason} class="ml-1 text-xs text-gray-500 dark:text-gray-300">
              ({outcome.reason})
            </span>
          </div>
          <ul :if={outcome.skipped != []} class="ml-4 text-xs text-gray-600 dark:text-gray-300">
            <li :for={skip <- outcome.skipped} class="font-mono">
              skipped {skip.action}: {skip.reason}
            </li>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  defp side_outcome(details, side) do
    case Map.get(details, side) || Map.get(details, Atom.to_string(side)) do
      %{} = outcome ->
        %{
          status: to_string(detail(outcome, :status) || "unknown"),
          reason: detail(outcome, :reason),
          skipped:
            outcome
            |> detail(:skipped)
            |> List.wrap()
            |> Enum.filter(&is_map/1)
            |> Enum.map(&%{action: detail(&1, :action), reason: detail(&1, :reason)})
        }

      _ ->
        nil
    end
  end

  defp detail(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp body_status_class(status) when status in ["applied", "streamed"],
    do: "text-green-700 dark:text-green-400"

  defp body_status_class("skipped"), do: "text-amber-700 dark:text-amber-400"
  defp body_status_class(_unchanged), do: "text-gray-600 dark:text-gray-300"

  defp render_transformation(type, details) when is_map(details) do
    case type do
      "headers" ->
        assigns = %{type: type, details: details}

        ~H"""
        <div>
          <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">{@type}</span>
          <div class="mt-1 space-y-1 text-sm">
            <div :if={@details["add"] && map_size(@details["add"]) > 0}>
              <span class="text-green-600 dark:text-green-400">+ Add:</span>
              <%= for {key, value} <- @details["add"] do %>
                <div class="ml-4 font-mono text-xs">
                  {key}: {value}
                </div>
              <% end %>
            </div>
            <%!-- `set` replaces any header of the same name
                 (`Plugins.Rewrite`); it was not drawn, so a Rewrite of only
                 `set` headers showed an empty list. --%>
            <div :if={@details["set"] && map_size(@details["set"]) > 0}>
              <span class="text-green-600 dark:text-green-400">= Set:</span>
              <%= for {key, value} <- @details["set"] do %>
                <div class="ml-4 font-mono text-xs">
                  {key}: {value}
                </div>
              <% end %>
            </div>
            <div :if={@details["modify"] && map_size(@details["modify"]) > 0}>
              <span class="text-blue-600 dark:text-blue-400">~ Modify:</span>
              <%= for {key, value} <- @details["modify"] do %>
                <div class="ml-4 font-mono text-xs">
                  {key}: {value}
                </div>
              <% end %>
            </div>
            <div :if={@details["remove"] && length(@details["remove"]) > 0}>
              <span class="text-red-600 dark:text-red-400">- Remove:</span>
              <%= for key <- @details["remove"] do %>
                <div class="ml-4 font-mono text-xs">
                  {key}
                </div>
              <% end %>
            </div>
          </div>
        </div>
        """

      _ ->
        assigns = %{type: type, details: details}

        ~H"""
        <div>
          <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">{@type}</span>
          <div class="mt-1 font-mono text-xs text-gray-700 dark:text-gray-300">
            {format_transformation_details(@details)}
          </div>
        </div>
        """
    end
  end

  defp render_transformation_list(details) when is_list(details) do
    assigns = %{details: details}

    ~H"""
    <div class="space-y-2">
      <%= for item <- @details do %>
        <div class="pl-2 border-l-2 border-gray-300 dark:border-gray-600">
          {render_single_transformation(item)}
        </div>
      <% end %>
    </div>
    """
  end

  defp render_single_transformation(%{"type" => type} = item) do
    render_transformation(type, Map.delete(item, "type"))
  end

  defp render_single_transformation(item) do
    assigns = %{item: item}

    ~H"""
    <div class="font-mono text-xs text-gray-700 dark:text-gray-300">
      {inspect(@item)}
    </div>
    """
  end

  defp format_transformation_details(details) when is_map(details) do
    Enum.map_join(details, ", ", fn {k, v} -> "#{k}: #{inspect(v)}" end)
  end

  @doc """
  Whether a body step filters its body as it passes or holds it
  (`Alternera.Plugin.streams/2`): a muted pill beside the step's name,
  on the editor's step cards and the preview's step rows. Their callers
  only hand one out when some body step of the section streams: holding is
  the norm, so it is only worth saying beside one that streams. `title`
  replaces the streaming pill's title (the preview, which always holds the
  body). A Script step that reads and writes no body gets `:head`
  instead: it runs on the head, before the body, and holds nothing,
  whichever mode it is in. It uses `<.icon>`: no stream row renders it,
  `step_outcomes/1` gets a `streaming` map only from the editor's preview.
  """
  attr :dom, :string,
    required: true,
    doc: "the id prefix; the pill is `<dom>-streams`, `<dom>-holds` or `<dom>-head`"

  attr :streams, :any,
    required: true,
    doc: "`true`, `{:holds, reason}`, or `:head` for a Script step that reads and writes no body"

  attr :title, :string, default: nil

  def streaming_cue(%{streams: true} = assigns) do
    ~H"""
    <span
      id={"#{@dom}-streams"}
      data-streams
      title={@title || "Filters the body as it passes, without holding it"}
      aria-label="Streams the body"
      class="alternera-pill alternera-pill-gray gap-0.5 align-middle ml-1 font-normal"
    >
      <.icon name="hero-arrows-right-left" class="w-3 h-3" /> streams
    </span>
    """
  end

  # A Script step that reads and writes no body runs on the head, before
  # the body arrives, and holds nothing, whatever its mode says.
  def streaming_cue(%{streams: :head} = assigns) do
    ~H"""
    <span
      id={"#{@dom}-head"}
      data-head
      title="Reads and writes no body: runs on the head, before the body arrives, and holds nothing"
      aria-label="Runs on the head"
      class="alternera-pill alternera-pill-gray gap-0.5 align-middle ml-1 font-normal"
    >
      <.icon name="hero-bolt" class="w-3 h-3" /> runs on the head
    </span>
    """
  end

  def streaming_cue(%{streams: {:holds, reason}} = assigns) do
    assigns = assign(assigns, :reason, reason)

    ~H"""
    <span
      id={"#{@dom}-holds"}
      data-holds
      title={@reason}
      aria-label={"Holds the body: #{@reason}"}
      class="alternera-pill alternera-pill-gray gap-0.5 align-middle ml-1 font-normal"
    >
      <.icon name="hero-pause" class="w-3 h-3" /> holds the body
    </span>
    """
  end

  @doc """
  One row per pipeline step: its position, its step id and its plugin's
  name (`1. rewrite-1 · Rewrite`; a step recorded before steps had ids
  shows its plugin's name alone), the step's description when `descriptions`
  has one for its step id (a muted line under the label), its outcome
  (`applied`, `unavailable`, `failed`, `skipped`, `disabled`:
  a disabled step's row is muted), what the
  plugin recorded (a Rewrite step's rewrites, a Configuration
  step's overrides, anything else as key and value) and, for a failed or
  unavailable step, its error. A step that also ran on the response head
  shows that outcome on a line of its own (`response` in the entry,
  `Pipelines.StepOutcomes`). Entries of the stored step its plugin could
  not use (`skipped_entries`, `Alternera.Plugin.load/1`) are listed
  under it with their reasons: the step's badge says how its other entries
  went, so a skipped one is otherwise invisible. A step that wrote the
  exchange's variables shows them as they stood after its last phase
  (`vars` on its entries, `Pipelines.StepVars`): masked under
  `vars_scope` when one is given (the tenant id, as the executions views
  mask everything), or as they come when the caller masked them already
  (the editor's preview, `Pipelines.Preview.mask/2`). Its outputs
  (`outputs` on its entries, `Plugin.StepOutputs`) are shown the same
  way, the `headers` output's entries masked each as its header. A step
  that failed because the tenant has body transformations off links to the
  tenant's Settings page, where they are turned on, when `settings_tenant_id`
  is given.

  The entries are the nodes of the pipeline's tree in walk order: each is
  indented by its depth (`path`, `Pipelines.Node`), a step of On error is
  marked so, a container shows as Choice, Try or Cache with what it did
  (`branched` and the branch it took, or none; `caught` and the catch with
  the error's type; `hit` with the entry's age, `miss`, or `bypass` and
  why), a Respond step as `responded`, and a Call step as `called` with the
  called pipeline's steps nested under it (`calls`). A Request step's dry
  run (the editor's preview, which sends nothing) shows as "would call
  <method> <url> as <client>", the name from `client_names`.

  A step whose plugin reaches outside the proxy (`side_effect?/0`,
  `Pipelines.Catalogue.side_effect?/1`) carries a muted globe beside its
  plugin's name. In the editor's preview such a step may have a saved
  output (`saved_output` in its summary, `Pipelines.SavedStepOutputs.shown/2`),
  which is never listed as a summary entry, nor is the call's
  `fingerprint`; the caller renders it in `step_controls`, a slot rendered
  under each such row that has a step id (`controls_for` narrows it to
  some step ids), and `step_state`, at the right of the row's header line
  (the preview's `output_state_badge/1`); both are given `%{step_id,
  saved_output}`. With `step_state`, a row using a saved output gets a
  coloured left edge (blue; amber when stale), so the steps on real data
  stand out. Callers that pass neither slot get the cue alone.

  `steps` are the `summary.steps` entries of a pipeline execution, or a
  tester's step outcomes. Keys and the outcome are atoms on a live record and
  strings after the JSONB round trip; both render. Used inside stream rows,
  so its one icon, the cue, is a literal span.
  """
  attr :id, :string, required: true
  attr :steps, :list, required: true

  attr :descriptions, :map,
    default: %{},
    doc:
      "step id => description, from the pipeline's steps: an execution does not record descriptions"

  attr :vars_scope, :any,
    default: nil,
    doc: "the masking scope for the variables, or nil when they come masked"

  attr :client_names, :map,
    default: %{},
    doc:
      "client id => display name: a Request step's dry run (the editor's preview) says what it would call as whom"

  attr :settings_tenant_id, :string,
    default: nil,
    doc:
      "the tenant whose Settings page a step that failed with body transformations off links to; no link without one"

  attr :call_links, :map,
    default: nil,
    doc:
      "`call_links/2` of the execution the steps belong to: a Call step's row links to the editor of the pipeline it called while that still exists; no links without it (the editor's preview)"

  attr :call_responses, :map,
    default: nil,
    doc:
      "`%{actor, tenant_id}`, who is viewing and the tenant the steps ran in (`call_responses/2`): each call of a step's `calls` with an exchange gets a toggle that reads the call's response from that exchange as the viewer (`CallResponse`). Nil, the default, lists the calls without it (a host that cannot say who is viewing)"

  attr :controls_for, :any,
    default: nil,
    doc:
      "the step ids whose rows render `step_controls` (a list or MapSet), or nil for every step that reaches outside"

  attr :streaming, :map,
    default: %{},
    doc:
      "step id => `true`, `{:holds, reason}` (`Alternera.Plugin.streams/2`) or `:head`: the step's row carries `streaming_cue/1` (the editor's preview)"

  attr :streams_title, :string,
    default: nil,
    doc: "the title of a streaming step's cue, when it should say more than the default"

  attr :called_states, :boolean,
    default: false,
    doc:
      "a called pipeline's steps in the editor's preview: a step that reaches outside shows what its dry run used (`output_state_badge/1`), read-only, as the slot `step_state` shows it for the previewed pipeline's own"

  slot :step_state,
    doc:
      "rendered at the right of the header line of a step that reaches outside, given `%{step_id, saved_output}` (the editor's preview: what the step's dry run uses)"

  slot :step_controls,
    doc:
      "rendered under the row of a step that reaches outside, given `%{step_id, saved_output}` (the editor's preview: the saved output)"

  def step_outcomes(assigns) do
    # A variable a step wrote from a response header is masked as that
    # header too (`StepVars.header_marks/1`).
    marks = StepVars.header_marks(assigns.steps)

    assigns =
      assign(
        assigns,
        :rows,
        assigns.steps
        |> Enum.filter(&is_map/1)
        |> Enum.with_index(1)
        |> Enum.map(fn {step, position} -> step_outcome_row(step, position, assigns, marks) end)
      )

    ~H"""
    <div id={@id} class="space-y-2 min-w-0 wrap-anywhere">
      <div
        :for={row <- @rows}
        id={"#{@id}-#{row.position}"}
        data-step-outcome={row.outcome}
        data-depth={row.depth}
        data-section={row.section}
        data-side={row.side}
        class={[
          "py-2 first:pt-0",
          depth_class(row.depth),
          row.outcome == "disabled" && "opacity-60",
          ((@step_state != [] and stated?(row, @controls_for)) or
             (@called_states and row.outside?)) and saved_edge(row.saved_output)
        ]}
      >
        <div class="flex flex-wrap items-center gap-2 text-sm">
          <span class="font-medium text-gray-800 dark:text-gray-200">
            {row.position}. <span :if={row.step_id} data-step-id>{row.step_id} · </span>{row.name}
            <%!-- A literal span rather than <.icon>: this renders inside
                 stream rows (CLAUDE.md's stream carve-out). --%>
            <span
              :if={row.outside?}
              id={"#{@id}-#{row.position}-outside"}
              data-outside
              role="img"
              title="Reaches outside the proxy"
              aria-label="Reaches outside the proxy"
              class="hero-globe-alt w-3.5 h-3.5 ml-0.5 align-middle text-amber-600 dark:text-amber-400"
            />
            <.streaming_cue
              :if={row.step_id != nil and Map.has_key?(@streaming, row.step_id)}
              dom={"#{@id}-#{row.position}"}
              streams={Map.fetch!(@streaming, row.step_id)}
              title={@streams_title}
            />
          </span>
          <%!-- The pipeline a Call step called, and its editor while it
               exists. A literal span rather than <.icon>: this renders
               inside stream rows (CLAUDE.md's stream carve-out). --%>
          <span
            :if={row.called}
            id={"#{@id}-#{row.position}-called"}
            data-called-pipeline={row.called.id}
            class="text-xs text-gray-600 dark:text-gray-300 break-words"
          >
            → {called_name(row.called, @call_links)}
          </span>
          <%!-- The called pipeline: its flow, previewing this exchange.
               A literal span rather than <.icon>: a stream row. --%>
          <.link
            :if={row.called && called_exists?(row.called, @call_links)}
            id={"#{@id}-#{row.position}-called-pipeline"}
            data-workbench-open={
              FlowComponents.workbench_key(row.called.id, @call_links.exchange_id, tab: :executions)
            }
            navigate={
              FlowComponents.flow_path(row.called.id, @call_links.exchange_id,
                tenant_id: @call_links.tenant_id,
                tab: :executions
              )
            }
            data-no-expand
            title="The called pipeline, previewing this exchange"
            aria-label={"Pipeline #{called_name(row.called, @call_links)}"}
            class="inline-flex items-center gap-1 px-2 py-1 text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300 rounded hover:bg-gray-100 dark:hover:bg-gray-800"
          >
            <span class="hero-rectangle-group w-3.5 h-3.5" /> Pipeline
          </.link>
          <%!-- The run an Async step started, an exchange of its own.
               A literal span rather than <.icon>: a stream row. --%>
          <.link
            :if={row.run_exchange_id}
            id={"#{@id}-#{row.position}-run"}
            navigate={"/search?exchange_id=#{row.run_exchange_id}"}
            data-no-expand
            title={"The run this step started, exchange #{row.run_exchange_id}"}
            aria-label="The run this step started"
            class="inline-flex items-center gap-1 px-2 py-1 text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300 rounded hover:bg-gray-100 dark:hover:bg-gray-800"
          >
            <span class="hero-arrow-top-right-on-square w-3.5 h-3.5" /> Run
          </.link>
          <span class={[
            "px-1.5 py-0.5 rounded text-xs font-medium",
            outcome_class(row.outcome)
          ]}>
            {row.outcome}
          </span>
          <%!-- The step's own time in the phase its entry records (the
                request head, mostly); later phases show theirs on their
                own lines below. --%>
          <span
            :if={row.time}
            id={"#{@id}-#{row.position}-time"}
            data-step-time
            title={step_time_title(row.phase)}
            class="font-mono text-xs text-gray-500 dark:text-gray-300"
          >
            {row.time}
          </span>
          <span
            :if={row.reductions}
            id={"#{@id}-#{row.position}-reductions"}
            data-step-reductions
            title={step_reductions_title(row.phase, row.reductions)}
            class="font-mono text-xs text-gray-500 dark:text-gray-300"
          >
            {FormatHelpers.format_reductions(row.reductions)} red<.outside_mark
              :if={row.outside_beam}
              id={"#{@id}-#{row.position}-outside-beam"}
              title={row.outside_beam}
            />
          </span>
          <.step_memory memory={row.memory} phase={row.phase} />
          <span
            :if={row.note}
            id={"#{@id}-#{row.position}-note"}
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            {row.note}
          </span>
          <span
            :if={row.section == "on_error"}
            class="alternera-pill alternera-pill-amber"
          >
            On error
          </span>
          <%!-- The side a step ran on: Before (request), After (response),
               or the own Implementation steps'. --%>
          <span
            :if={row.section != "on_error" and row.side}
            id={"#{@id}-#{row.position}-side"}
            data-step-side={row.side}
            class="alternera-pill alternera-pill-gray"
          >
            {row.side}
          </span>
          <span
            :if={@step_state != [] and stated?(row, @controls_for)}
            id={"#{@id}-#{row.position}-state"}
            class="ml-auto"
          >
            {render_slot(@step_state, %{step_id: row.step_id, saved_output: row.saved_output})}
          </span>
          <span
            :if={@called_states and row.outside?}
            id={"#{@id}-#{row.position}-state"}
            class="ml-auto"
          >
            <.output_state_badge
              id={"#{@id}-#{row.position}-state-badge"}
              saved={row.saved_output}
            />
          </span>
        </div>
        <p
          :if={row.description}
          id={"#{@id}-#{row.position}-description"}
          class="mt-0.5 text-xs text-gray-500 dark:text-gray-400 whitespace-pre-line break-words"
        >
          {row.description}
        </p>
        <p :if={row.error} class="mt-1 text-xs text-red-700 dark:text-red-400 break-all">
          <span :if={row.error_type} class="font-mono">{row.error_type}:</span> {row.error}
          <.link
            :if={@settings_tenant_id && transformations_off?(row)}
            id={"#{@id}-#{row.position}-body-transformations-settings"}
            navigate={"/tenants/#{@settings_tenant_id}?tenants_tab=settings"}
            class="ml-1 font-medium underline text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
          >
            Turn on body transformations
          </.link>
        </p>
        <%!-- What a Call step gave its callee (each as `input.<name>`),
             above what the callee ran with it. --%>
        <.step_values
          :if={row.inputs != []}
          id={"#{@id}-#{row.position}-inputs"}
          label="Inputs"
          data="data-input"
          values={row.inputs}
        />
        <div
          :if={row.calls != []}
          id={"#{@id}-#{row.position}-calls"}
          class="mt-1 ml-4 pl-2 border-l border-gray-200 dark:border-gray-700"
        >
          <.step_outcomes
            id={"#{@id}-#{row.position}-calls-list"}
            steps={row.calls}
            descriptions={%{}}
            vars_scope={@vars_scope}
            client_names={@client_names}
            settings_tenant_id={@settings_tenant_id}
            call_links={@call_links}
            call_responses={@call_responses}
            called_states={@called_states or @step_state != []}
          />
        </div>
        <div
          :if={row.skipped != []}
          id={"#{@id}-#{row.position}-skipped"}
          class="mt-1 ml-4 text-xs text-amber-700 dark:text-amber-300"
        >
          <p>
            {length(row.skipped)} {if length(row.skipped) == 1,
              do: "entry was not applied",
              else: "entries were not applied"}:
          </p>
          <ul class="ml-4 list-disc">
            <li :for={entry <- row.skipped} class="break-all">{entry}</li>
          </ul>
        </div>
        <p
          :if={row.would_call}
          id={"#{@id}-#{row.position}-would-call"}
          data-would-call
          class="mt-1 ml-4 text-xs font-mono text-gray-700 dark:text-gray-300 break-all"
        >
          {row.would_call}
        </p>
        <div
          :if={is_map(row.summary) and map_size(row.summary) > 0}
          id={"#{@id}-#{row.position}-summary"}
          class="mt-1 ml-4 space-y-1"
        >
          <div
            :for={
              {{key, value}, index} <-
                row.summary |> Enum.sort_by(&to_string(elem(&1, 0))) |> Enum.with_index()
            }
            data-summary={key}
          >
            {render_step_summary(
              "#{@id}-#{row.position}-summary-#{index}",
              to_string(key),
              value,
              @call_responses
            )}
          </div>
        </div>
        <.step_changes
          :if={row.changes != []}
          id={"#{@id}-#{row.position}-changes"}
          changes={row.changes}
        />
        <%!-- The variables, the context the step wrote (spec 063, each as
             `context.<name>`) and the values it left for the later steps
             of its pipeline (`Plugin.StepOutputs`): `step_values/1`. --%>
        <.step_values
          :if={row.vars != []}
          id={"#{@id}-#{row.position}-vars"}
          label="Variables"
          data="data-var"
          values={row.vars}
        />
        <.step_values
          :if={row.context != []}
          id={"#{@id}-#{row.position}-context"}
          label="Context"
          data="data-context"
          values={row.context}
        />
        <.step_values
          :if={row.outputs != []}
          id={"#{@id}-#{row.position}-outputs"}
          label={row.outputs_label}
          data="data-output"
          values={row.outputs}
        />
        <div
          :if={row.response}
          id={"#{@id}-#{row.position}-response"}
          data-response-outcome={row.response.outcome}
          class="mt-1 ml-4 text-xs"
        >
          <span class="text-gray-600 dark:text-gray-300">Response</span>
          <span class={["ml-1 px-1.5 py-0.5 rounded font-medium", outcome_class(row.response.outcome)]}>
            {row.response.outcome}
          </span>
          <span
            :if={row.response.time}
            data-step-time
            title={step_time_title("response")}
            class="ml-1 font-mono text-gray-500 dark:text-gray-300"
          >
            {row.response.time}
          </span>
          <span
            :if={row.response.reductions}
            data-step-reductions
            title={step_reductions_title("response", row.response.reductions)}
            class="ml-1 font-mono text-gray-500 dark:text-gray-300"
          >
            {FormatHelpers.format_reductions(row.response.reductions)} red<.outside_mark
              :if={row.response.outside_beam}
              title={row.response.outside_beam}
            />
          </span>
          <.step_memory memory={row.response.memory} phase="response" class="ml-1" />
          <p :if={row.response.error} class="mt-1 text-red-700 dark:text-red-400 break-all">
            {row.response.error}
          </p>
        </div>
        <div
          :for={body <- row.bodies}
          id={"#{@id}-#{row.position}-#{body.side}-body"}
          data-body-outcome={body.outcome}
          class="mt-1 ml-4 text-xs"
        >
          <span class="text-gray-600 dark:text-gray-300">{body_label(body.side)}</span>
          <span class={["ml-1 px-1.5 py-0.5 rounded font-medium", outcome_class(body.outcome)]}>
            {body.outcome}
          </span>
          <span
            :if={body.time}
            data-step-time
            title={step_time_title("#{body.side}_body")}
            class="ml-1 font-mono text-gray-500 dark:text-gray-300"
          >
            {body.time}
          </span>
          <span
            :if={body.reductions}
            data-step-reductions
            title={step_reductions_title("#{body.side}_body", body.reductions)}
            class="ml-1 font-mono text-gray-500 dark:text-gray-300"
          >
            {FormatHelpers.format_reductions(body.reductions)} red<.outside_mark
              :if={body.outside_beam}
              title={body.outside_beam}
            />
          </span>
          <.step_memory memory={body.memory} phase={"#{body.side}_body"} class="ml-1" />
          <span :if={body.reason} class="ml-1 text-gray-500 dark:text-gray-300">
            ({body.reason})
          </span>
          <.capped_value
            :for={{{key, value}, index} <- Enum.with_index(body.entries)}
            id={"#{@id}-#{row.position}-#{body.side}-body-summary-#{index}"}
            label={"#{key}: "}
            text={value}
            attrs={%{"data-body-summary" => key}}
            class="ml-1 text-gray-600 dark:text-gray-300"
          />
          <p
            :if={body.would_call}
            id={"#{@id}-#{row.position}-#{body.side}-body-would-call"}
            data-would-call
            class="mt-1 font-mono text-gray-700 dark:text-gray-300 break-all"
          >
            {body.would_call}
          </p>
          <p :if={body.error} class="mt-1 text-red-700 dark:text-red-400 break-all">
            {body.error}
          </p>
        </div>
        <div
          :if={
            @step_controls != [] and row.outside? and row.step_id != nil and
              controls_for?(@controls_for, row.step_id)
          }
          id={"#{@id}-#{row.position}-controls"}
          class="mt-1 ml-4"
        >
          {render_slot(@step_controls, %{step_id: row.step_id, saved_output: row.saved_output})}
        </div>
      </div>
    </div>
    """
  end

  @doc """
  What a Call step's row needs to link to the pipeline it called
  (`step_outcomes/1`'s `call_links`): the tenant, where the editor returns
  to, the exchange, and the called pipelines that still exist
  (`CalledPipelines.put_on_executions/2`, put on the execution where it
  was read).
  """
  def call_links(execution, return_to) do
    %{
      tenant_id: Map.get(execution, :tenant_id),
      return_to: return_to,
      exchange_id: Map.get(execution, :exchange_id),
      called: CalledPipelines.called(execution)
    }
  end

  # The pipeline a Call step called, as its summary records it.
  defp called_pipeline(plugin, %{} = summary)
       when plugin in [:call, "call", :for_each, "for_each", :async, "async"] do
    case detail(summary, :pipeline_id) do
      id when is_binary(id) ->
        %{
          id: id,
          name: detail(summary, :pipeline_name),
          # The revision it ran at, on a call recorded since revisions.
          revision: detail(summary, :pipeline_revision)
        }

      _no_pipeline ->
        nil
    end
  end

  defp called_pipeline(_plugin, _summary), do: nil

  # The exchange an Async step's run is recorded under: none in a dry run,
  # which ran in place, nor for a run not recorded or a skipped step.
  defp run_exchange_id(plugin, %{} = summary) when plugin in [:async, "async"] do
    if detail(summary, :dry_run) == true or detail(summary, :recorded) == false do
      nil
    else
      case detail(summary, :exchange_id) do
        id when is_binary(id) and id != "" -> id
        _none -> nil
      end
    end
  end

  defp run_exchange_id(_plugin, _summary), do: nil

  # The row names the called pipeline in its header, so the summary does not.
  defp without_called(summary, nil), do: summary

  defp without_called(%{} = summary, _called),
    do:
      Map.drop(summary, [
        :pipeline_id,
        :pipeline_name,
        :pipeline_revision,
        "pipeline_id",
        "pipeline_name",
        "pipeline_revision"
      ])

  defp without_called(summary, _called), do: summary

  defp called_exists?(called, %{called: %{} = existing}), do: Map.has_key?(existing, called.id)
  defp called_exists?(_called, _links), do: false

  # Its name now while it exists, else the one the step recorded.
  defp called_name(called, links) do
    existing = (links && links.called) || %{}
    Map.get(existing, called.id) || called.name || called.id
  end

  # One step of `step_outcomes/1`: what its row shows.
  # The step failed because the tenant has body transformations off
  # (`BodyRewrite.Unheld.transformations_off/0`).
  defp transformations_off?(%{error_type: type, error: error}),
    do:
      to_string(type) == "body_unavailable" and is_binary(error) and
        String.contains?(error, Unheld.transformations_off().reason)

  # The `headers` output is a header map: each entry masked as the header
  # it is, and shown as headers.
  @output_marks %{"headers" => "*"}

  defp step_outcome_row(step, position, assigns, marks) do
    plugin = detail(step, :plugin)
    outcome = to_string(detail(step, :outcome) || "unknown")

    response = step_response_outcome(step)
    bodies = step_body_outcomes(step, assigns.client_names)

    type = detail(step, :type)
    summary = detail(step, :summary)
    time_us = step_time_us(step)
    calls = List.wrap(detail(step, :calls)) |> Enum.filter(&is_map/1)

    body_summaries =
      for side <- [:request, :response],
          recorded = ExchangeChanges.step_body_outcome(step, side),
          is_map(recorded),
          do: detail(recorded, :summary)

    called = called_pipeline(plugin, summary)
    # A Response cache step's lookup, or its Close's keep, said as a cache
    # container's outcome is (`CacheOutcome.step/3`).
    cached = CacheOutcome.step(plugin, outcome, summary)

    %{
      position: position,
      called: called,
      run_exchange_id: run_exchange_id(plugin, summary),
      name: step_row_name(type, plugin),
      depth: depth(detail(step, :path)),
      section: to_string(detail(step, :section) || section_of(detail(step, :path)) || ""),
      side: step_side(step),
      note: if(cached, do: cached.note, else: container_note(outcome, step)),
      error_type: detail(step, :error_type),
      calls: calls,
      time: step_row_time(time_us, calls),
      reductions: step_row_reductions(step_reductions(step), calls),
      outside_beam: step_outside_title(step),
      memory: step_memory_of(step),
      phase: detail(step, :phase),
      step_id: step_id(detail(step, :id)),
      description: step_description(assigns.descriptions, detail(step, :id)),
      outcome:
        if(cached,
          do: cached.outcome,
          else: step_badge(outcome, Enum.reject([response | bodies], &is_nil/1))
        ),
      summary:
        summary
        |> without_cache(cached)
        |> without_own_time(time_us)
        |> without_would_call()
        |> without_internal()
        |> without_pivot_status(plugin, detail(step, :outputs))
        |> shown_summary()
        |> without_called(called)
        |> shown_urls(assigns.vars_scope),
      outside?: is_nil(type) and outside_plugin?(plugin),
      saved_output: saved_output([summary | body_summaries]),
      would_call: would_call(summary, assigns.client_names),
      error: detail(step, :error),
      skipped: List.wrap(detail(step, :skipped_entries)),
      response: response,
      bodies: bodies,
      changes: shown_changes(step, assigns.vars_scope, marks),
      vars:
        step
        |> shown_vars(assigns.vars_scope, marks)
        |> Enum.map(fn {name, _text} = var -> folded_var(var, Map.get(marks, name)) end),
      inputs:
        step
        |> shown_named(:inputs, "input", assigns.vars_scope, marks)
        |> Enum.map(fn {name, _text} = entry ->
          folded_var(entry, Map.get(marks, String.replace_prefix(name, "input.", "")))
        end),
      context:
        step
        # Shown as `context.<name>`, the key its mark has (`Location.mark_key/1`).
        |> shown_named(:context, "context", assigns.vars_scope, StepVars.context_marks(marks))
        |> Enum.map(fn {name, _text} = entry ->
          folded_var(entry, Map.get(marks, name))
        end),
      outputs_label: outputs_label(plugin, detail(step, :outcome), summary),
      outputs:
        step
        |> shown_outputs(assigns.vars_scope)
        |> Enum.map(fn {name, _text} = output ->
          folded_var(output, Map.get(@output_marks, name))
        end)
    }
  end

  # A pivot's summary repeats the status its outputs show: once is enough.
  defp without_pivot_status(summary, plugin, %{} = outputs)
       when plugin in ["upstream", "continue"] and is_map(summary) do
    if Map.has_key?(outputs, "status") or Map.has_key?(outputs, :status),
      do: summary |> Map.delete(:status) |> Map.delete("status"),
      else: summary
  end

  defp without_pivot_status(summary, _plugin, _outputs), do: summary

  # A pivot skipped because the request side answered (`Runner`'s
  # `record_pivot`) never ran: its outputs are that answer, which After
  # reads as it would the upstream's. The label names who gave it, as the
  # reason does.
  defp outputs_label(plugin, outcome, summary)
       when plugin in ["upstream", "continue"] and outcome in [:skipped, "skipped"] do
    case summary_reason(summary) do
      "the cache answered" -> "Outputs, the answer the cache gave:"
      "Before answered" -> "Outputs, the answer Before gave:"
      _other -> "Outputs, the answer it was given:"
    end
  end

  defp outputs_label(_plugin, _outcome, _summary), do: "Outputs"

  defp summary_reason(%{} = summary),
    do: to_string(Map.get(summary, :reason) || Map.get(summary, "reason"))

  defp summary_reason(_summary), do: nil

  defp step_response_outcome(step) do
    case phase_outcome(detail(step, :response)) do
      nil ->
        nil

      outcome ->
        response = detail(step, :response)

        outcome
        |> Map.put(:time, phase_time(response))
        |> Map.put(:reductions, step_reductions(response))
        |> Map.put(:outside_beam, step_outside_title(response))
        |> Map.put(:memory, step_memory_of(response))
    end
  end

  defp step_body_outcomes(step, client_names) do
    for side <- [:request, :response],
        recorded = ExchangeChanges.step_body_outcome(step, side),
        body = phase_outcome(recorded),
        body != nil,
        do:
          body
          |> Map.merge(body_details(recorded))
          |> Map.put(:side, side)
          |> Map.put(:would_call, would_call(detail(recorded, :summary), client_names))
  end

  defp step_row_name(nil, plugin), do: step_plugin_name(plugin)
  defp step_row_name(false, plugin), do: step_plugin_name(plugin)
  defp step_row_name(type, _plugin), do: container_name(type)

  # A Call step records 0; its callees record their own time.
  defp step_row_time(nil, _calls), do: nil
  defp step_row_time(0, [_ | _]), do: nil
  defp step_row_time(time_us, _calls), do: format_time_us(time_us)

  # Its reductions alike: a Call step records 0, its callees their own.
  defp step_row_reductions(0, [_ | _]), do: nil
  defp step_row_reductions(reductions, _calls), do: reductions

  defp stated?(row, controls_for),
    do: row.outside? and row.step_id != nil and controls_for?(controls_for, row.step_id)

  # The left edge of a row whose step uses a saved output.
  defp saved_edge(%{} = saved) do
    if output_state(saved) == "stale",
      do: "border-l-2 pl-2 border-amber-400 dark:border-amber-500",
      else: "border-l-2 pl-2 border-blue-400 dark:border-blue-500"
  end

  defp saved_edge(_none), do: nil

  @doc """
  What a step that reaches outside uses in the editor's preview, from its
  `saved_output` (`Pipelines.SavedStepOutputs.shown/2`, nil for none): `"dry"`
  (no output: its dry run writes nothing), `"dropped"` (the output's writes
  were too large to keep), `"partial"` (some of its writes were, the rest
  are used), `"stale"` (the call it resolves now differs),
  `"recorded"` (an output from a call live traffic recorded) or `"ran"` (an output
  of a run from the editor).
  """
  @spec output_state(map() | nil) :: String.t()
  def output_state(nil), do: "dry"

  def output_state(%{} = saved) do
    cond do
      detail(saved, :writes_partial?) == true -> "partial"
      detail(saved, :writes_kept?) == false -> "dropped"
      detail(saved, :stale?) == true -> "stale"
      detail(saved, :source) == "recorded" -> "recorded"
      true -> "ran"
    end
  end

  @doc """
  The badge saying what a step that reaches outside uses
  (`output_state/1`): "Dry run · writes nothing", "Using output of a run",
  "Using recorded call", either "· stale", or "Output too large to keep".
  Shared by the preview's step row and the step's card in the editor; the
  row renders inside stream rows elsewhere, so the icons are literal
  spans rather than <.icon> (CLAUDE.md's stream carve-out).
  """
  attr :id, :string, required: true
  attr :saved, :map, default: nil

  def output_state_badge(assigns) do
    assigns = assign(assigns, :state, output_state(assigns.saved))

    ~H"""
    <span
      id={@id}
      data-state={@state}
      class={[
        "inline-flex items-center gap-1 px-1.5 py-0.5 rounded text-xs font-medium whitespace-nowrap",
        state_class(@state)
      ]}
    >
      <span class={[state_icon(@state), "w-3.5 h-3.5"]} aria-hidden="true" />
      {state_label(@state, @saved)}
    </span>
    """
  end

  defp state_class("dry"),
    do:
      "border border-dashed border-gray-300 text-gray-600 dark:border-gray-600 dark:text-gray-300"

  defp state_class("ran"),
    do: "bg-blue-50 text-blue-800 dark:bg-blue-900/40 dark:text-blue-200"

  defp state_class("recorded"),
    do: "bg-blue-50 text-blue-800 dark:bg-blue-900/40 dark:text-blue-200"

  defp state_class("stale"),
    do: "alternera-pill-amber"

  defp state_class(state) when state in ["dropped", "partial"],
    do: "alternera-pill-gray"

  defp state_icon("dry"), do: "hero-minus-circle"
  defp state_icon("ran"), do: "hero-play"
  defp state_icon("recorded"), do: "hero-clock"
  defp state_icon("stale"), do: "hero-exclamation-triangle"
  defp state_icon("dropped"), do: "hero-archive-box-x-mark"
  defp state_icon("partial"), do: "hero-archive-box"

  defp state_label("dry", _saved), do: "Dry run · writes nothing"
  defp state_label("ran", _saved), do: "Using output of a run"
  defp state_label("recorded", _saved), do: "Using recorded call"
  defp state_label("dropped", _saved), do: "Output too large to keep"
  defp state_label("partial", _saved), do: "Using output of a run · part too large to keep"

  defp state_label("stale", saved) do
    if detail(saved, :source) == "recorded",
      do: "Using recorded call · stale",
      else: "Using output of a run · stale"
  end

  defp controls_for?(nil, _step_id), do: true
  defp controls_for?(ids, step_id), do: step_id in ids

  defp outside_plugin?(nil), do: false

  defp outside_plugin?(id) do
    case StepKinds.fetch(to_string(id)) do
      {:ok, plugin} -> Catalogue.side_effect?(plugin)
      :error -> false
    end
  end

  # A saved output a dry-run step wrote (`Pipelines.SavedStepOutputs.shown/2`),
  # from the head's summary or a body phase's.
  defp saved_output(summaries) do
    Enum.find_value(summaries, fn
      %{} = summary ->
        case detail(summary, :saved_output) do
          %{} = saved -> saved
          _ -> nil
        end

      _other ->
        nil
    end)
  end

  # What a step that reaches outside records for the preview's own use: the
  # call's fingerprint and resolved call (the row already says "would call"),
  # and the saved output, which the caller shows.
  @internal_summary_keys [
    :fingerprint,
    :saved_output,
    :call,
    :header_vars,
    :header_outputs,
    :writes_response,
    "fingerprint",
    "saved_output",
    "call",
    "header_vars",
    "header_outputs",
    "writes_response"
  ]

  # The note says what the cache did, so the summary does not.
  defp without_cache(%{} = summary, %{}), do: Map.drop(summary, [:cache, "cache"])
  defp without_cache(summary, _cached), do: summary

  defp without_internal(%{} = summary), do: Map.drop(summary, @internal_summary_keys)
  defp without_internal(summary), do: summary

  @doc """
  How many of `steps` ended in each outcome, one badge per outcome with
  the colour `step_outcomes/1` gives it (`2 applied`, `1 failed`), applied
  and failed first. Renders nothing for no steps. `steps` are outcome
  entries as `step_outcomes/1` takes them; only their `outcome` is read,
  so a step counts once, under the outcome of the phase it belongs to.
  """
  attr :id, :string, required: true
  attr :steps, :list, required: true

  def outcome_counts(assigns) do
    assigns = assign(assigns, :counts, count_outcomes(assigns.steps))

    ~H"""
    <span :if={@counts != []} id={@id} class="inline-flex flex-wrap items-center gap-1">
      <span
        :for={{outcome, count} <- @counts}
        data-outcome-count={outcome}
        class={["px-1.5 py-0.5 rounded text-xs font-medium", outcome_class(outcome)]}
      >
        {count} {outcome}
      </span>
    </span>
    """
  end

  @outcome_order ~w(applied responded failed caught branched called hit miss bypass unavailable skipped disabled)

  defp count_outcomes(steps) do
    steps
    |> Enum.filter(&is_map/1)
    |> Enum.frequencies_by(&to_string(detail(&1, :outcome) || "unknown"))
    |> Enum.sort_by(fn {outcome, _count} ->
      {Enum.find_index(@outcome_order, &(&1 == outcome)) || length(@outcome_order), outcome}
    end)
  end

  @doc """
  What a recorded step changed (its Changes record, `written`, every
  phase's), one `%{label, op, old, new}` each, masked under `scope` (the
  execution's tenant id; nil shows it unmasked) as `step_outcomes/1` shows
  it: the flow's As recorded draws them in the step's box.
  """
  @spec step_changes(map(), String.t() | nil) :: [map()]
  def step_changes(step, scope), do: shown_changes(step, scope, StepVars.header_marks([step]))

  # The step's Changes record (`Pipelines.Runner`), every phase's in order:
  # each write that changed what its location held, as a row naming the
  # location, the operation and the values before and after, masked under
  # `scope` when one is given (`StepVars.shown_change/5`).
  defp shown_changes(step, scope, marks) do
    {tenant_id, scope} =
      cond do
        scope == nil -> {nil, :unmasked}
        is_binary(scope) -> {scope, scope}
        true -> {nil, scope}
      end

    [step | Enum.map([:request_body, :response, :response_body], &detail(step, &1))]
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(&List.wrap(detail(&1, :written)))
    |> Enum.flat_map(fn change ->
      at = detail(change, :at)

      case is_map(at) && Location.parse(at) do
        {:ok, location} ->
          shown = &(&1 |> StepVars.shown_change(at, tenant_id, scope, marks) |> change_text())

          [
            %{
              label: Location.describe(location),
              op: to_string(detail(change, :op)),
              old: shown.(detail(change, :old)),
              new: shown.(detail(change, :new))
            }
          ]

        _unknown ->
          []
      end
    end)
  end

  defp change_text(nil), do: nil
  defp change_text(%{"bytes" => bytes}) when is_integer(bytes), do: "#{bytes} bytes"
  defp change_text(value) when is_binary(value), do: value
  defp change_text(value), do: summary_text(value)

  # The variables after the step's last phase that wrote them, sorted by
  # name, as text: masked under `scope` when one is given.
  defp shown_vars(step, scope, marks) do
    vars =
      [step | Enum.map([:request_body, :response, :response_body], &detail(step, &1))]
      |> Enum.filter(&is_map/1)
      |> Enum.map(&detail(&1, :vars))
      |> Enum.filter(&is_map/1)
      |> List.last()

    case vars && with_outer(vars) do
      nil ->
        []

      vars when scope == nil ->
        vars |> StepVars.shown(nil, :unmasked, marks) |> Enum.sort()

      vars ->
        tenant_id = if is_binary(scope), do: scope
        vars |> StepVars.shown(tenant_id, scope, marks) |> Enum.sort()
    end
  end

  # The context the step wrote (spec 063: `context` on its entry, name =>
  # value, in the phase that wrote it), each as `context.<name>`, or the
  # inputs a Call step gave its callee (`inputs`, after binding), each as
  # `input.<name>` as the callee reads them; sorted, as text: masked under
  # `scope` as a variable of that name is.
  defp shown_named(step, key, prefix, scope, marks) do
    values =
      [step | Enum.map([:request_body, :response, :response_body], &detail(step, &1))]
      |> Enum.filter(&is_map/1)
      |> Enum.map(&detail(&1, key))
      |> Enum.filter(&(is_map(&1) and map_size(&1) > 0))
      |> Enum.reduce(%{}, &Map.merge(&2, &1))

    shown =
      cond do
        values == %{} ->
          %{}

        scope == nil ->
          StepVars.shown(values, nil, :unmasked, marks)

        true ->
          tenant_id = if is_binary(scope), do: scope
          StepVars.shown(values, tenant_id, scope, marks)
      end

    shown
    |> Enum.map(fn {name, text} -> {"#{prefix}.#{name}", text} end)
    |> Enum.sort()
  end

  # The values the pipelines inside a wrapper wrote to its inner
  # parameters are held in the variables under a key no variable can have
  # (`Location.outer_key/0`, spec 059 FR-021, Q10): shown each as
  # `outer.<name>`, never as a variable of that name; as `outer` when
  # the record cut them short together.
  # A preview's step record holds them as JSON text.
  defp with_outer(vars) do
    case Map.pop(vars, Location.outer_key()) do
      {nil, vars} ->
        vars

      {%{"$cut" => true} = cut, vars} ->
        Map.put(vars, "outer", cut)

      {%{} = written, vars} ->
        put_outer(vars, written)

      {text, vars} when is_binary(text) ->
        case Jason.decode(text) do
          {:ok, %{} = written} -> put_outer(vars, written)
          _not_an_object -> Map.put(vars, "outer", text)
        end

      {other, vars} ->
        Map.put(vars, "outer", other)
    end
  end

  defp put_outer(vars, written) do
    Enum.reduce(written, vars, fn {name, value}, vars ->
      Map.put(vars, "outer.#{name}", value)
    end)
  end

  # The step's outputs (`Plugin.StepOutputs`) after its last phase that
  # left them, sorted by name, as text: each a value, masked under `scope`
  # as a variable is (`StepVars.shown/4`), and the `headers` output's
  # entries each as the header it is, and an output the step's summary
  # marks as a header (`StepVars.output_marks/1`) as that header.
  defp shown_outputs(step, scope) do
    phase =
      [step | Enum.map([:request_body, :response, :response_body], &detail(step, &1))]
      |> Enum.filter(&left_outputs?/1)
      |> List.last()

    outputs = phase && detail(phase, :outputs)
    marks = Map.merge(@output_marks, StepVars.output_marks(phase))

    case outputs do
      nil ->
        []

      outputs when scope == nil ->
        outputs |> StepVars.shown(nil, :unmasked, marks) |> Enum.sort()

      outputs ->
        tenant_id = if is_binary(scope), do: scope
        outputs |> StepVars.shown(tenant_id, scope, marks) |> Enum.sort()
    end
  end

  defp left_outputs?(%{} = phase) do
    case detail(phase, :outputs) do
      %{} = outputs -> map_size(outputs) > 0
      _none -> false
    end
  end

  defp left_outputs?(_phase), do: false

  # A shown variable, folded when its text is a JSON object or array (a
  # decoded body) or XML that `XmlFormatter` pretty-prints, and shown through
  # the monitor's body viewer (`step_value/1`); `fold: nil` otherwise, shown
  # inline as `name = text`, its start only when it is long
  # (`capped_value/1`). The text is already masked and cut
  # (`StepVars.shown/4`): a mask marker does not parse, so it stays inline;
  # a cut value's `head… (cut, N bytes)` folds when its head starts as JSON
  # or XML does, its head in the viewer with a note on what was recorded.
  #
  # A header map (`mark` "*": the `headers` output, a variable written from
  # a response's headers, `StepVars.header_marks/1`) is shown instead as
  # the monitor shows an exchange's headers (`details_kv_list/1`), folded
  # under its name and count. Its entries come masked each as the header
  # it is (`StepVars.shown/4` with the mark), as the monitor masks them.
  defp folded_var({name, text}, mark) do
    case mark == "*" && header_map(text) do
      %{} = headers -> %{name: name, text: text, fold: nil, headers: headers}
      _not_headers -> %{name: name, text: text, fold: fold(text), headers: nil}
    end
  end

  # A JSON object of header names to values (text, or a list of texts for a
  # repeated header); nil for anything else, and for no headers.
  defp header_map(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = headers} when map_size(headers) > 0 ->
        if Enum.all?(headers, fn {_name, value} -> header_value?(value) end),
          do: Map.new(headers, fn {name, value} -> {name, header_values(value)} end)

      _not_headers ->
        nil
    end
  end

  defp header_map(_text), do: nil

  defp header_value?(value) when is_binary(value), do: true
  defp header_value?(values) when is_list(values), do: Enum.all?(values, &is_binary/1)
  defp header_value?(_value), do: false

  # A repeated header: `StepVars.shown/4` writes each header's value as
  # text, so its values arrive as a JSON array; one row each, as the
  # monitor lists them.
  defp header_values("[" <> _rest = value) do
    case Jason.decode(value) do
      {:ok, [_ | _] = values} -> if Enum.all?(values, &is_binary/1), do: values, else: value
      _not_values -> value
    end
  end

  defp header_values(value), do: value

  # `StepVars`'s words for a value its record cut short.
  @cut_suffix ~r/… \(cut, (\d+) bytes\)\z/u

  defp fold(text) when is_binary(text) do
    case Regex.run(@cut_suffix, text, return: :index) do
      [{at, _length}, {bytes_at, bytes_length}] ->
        head = binary_part(text, 0, at)
        bytes = text |> binary_part(bytes_at, bytes_length) |> String.to_integer()
        cut_fold(head, bytes)

      nil ->
        whole_fold(text)
    end
  end

  defp fold(_text), do: nil

  defp whole_fold(text) do
    trimmed = String.trim_leading(text)

    cond do
      String.starts_with?(trimmed, ["{", "["]) -> json_fold(text)
      String.starts_with?(trimmed, "<") -> xml_fold(text)
      true -> nil
    end
  end

  # A cut value's head no longer parses; it is shown as far as it goes when
  # it starts as a JSON object or array or as XML.
  defp cut_fold(head, bytes) do
    trimmed = String.trim_leading(head)

    kind =
      cond do
        String.starts_with?(trimmed, ["{", "["]) -> "JSON"
        String.starts_with?(trimmed, "<") -> "XML"
        true -> nil
      end

    if kind do
      %{
        kind: kind,
        size: "#{FormatHelpers.format_bytes(bytes)}, cut",
        body: head,
        content_type: fold_content_type(kind),
        note:
          "The record kept the first #{FormatHelpers.format_bytes(byte_size(head))} " <>
            "of #{FormatHelpers.format_bytes(bytes)}."
      }
    end
  end

  defp json_fold(text) do
    case Jason.decode(text) do
      {:ok, value} when is_list(value) or is_map(value) -> whole(text, "JSON")
      _not_a_container -> nil
    end
  end

  defp xml_fold(text) do
    case XmlFormatter.prettify_xml(text) do
      {:ok, _pretty} -> whole(text, "XML")
      :error -> nil
    end
  end

  defp whole(text, kind),
    do: %{
      kind: kind,
      size: var_size(text),
      body: text,
      content_type: fold_content_type(kind),
      note: nil
    }

  defp fold_content_type("JSON"), do: "application/json"
  defp fold_content_type("XML"), do: "application/xml"

  # How much of a long inline value is shown before "Show more".
  @inline_cap 300
  # A trace label's characters shown before "Show more": what a host trace
  # cut its labels to before it kept them whole.
  @trace_label_cap 120

  # One step's variables, context or outputs (`folded_var/1` entries) under
  # its label: a short value inline as `name = text`, a long one by its
  # start (`capped_value/1`), a JSON or XML one folded under its name, kind
  # and size into the monitor's body viewer (`step_value/1`). `data` names
  # each value's data attribute (`data-var`, with `data-var-kind` on a
  # folded one).
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :data, :string, required: true
  attr :values, :list, required: true

  defp step_values(assigns) do
    assigns =
      assign(assigns, :indexed, Enum.with_index(assigns.values))

    ~H"""
    <div id={@id} class="mt-1 ml-4 text-xs min-w-0">
      <span class="text-gray-600 dark:text-gray-300">{@label}</span>
      <.capped_value
        :for={{value, index} <- @indexed}
        :if={value.fold == nil and value.headers == nil}
        id={"#{@id}-#{index}"}
        label={"#{value.name} = "}
        text={to_string(value.text)}
        attrs={%{@data => value.name}}
        class="ml-1 text-gray-600 dark:text-gray-300"
      />
      <.step_value
        :for={{value, index} <- @indexed}
        :if={value.fold}
        id={"#{@id}-#{index}"}
        name={value.name}
        fold={value.fold}
        attrs={%{@data => value.name, "#{@data}-kind" => value.fold.kind}}
      />
      <.step_headers
        :for={{value, index} <- @indexed}
        :if={value.headers}
        id={"#{@id}-#{index}"}
        name={value.name}
        headers={value.headers}
        attrs={%{@data => value.name, "#{@data}-kind" => "headers"}}
      />
    </div>
    """
  end

  # What a step changed (`shown_changes/3`), one line each: where, then the
  # value before and after. A value set where there was none reads as
  # added, a removal by the value it took away.
  attr :id, :string, required: true
  attr :changes, :list, required: true

  defp step_changes(assigns) do
    assigns = assign(assigns, :indexed, Enum.with_index(assigns.changes))

    ~H"""
    <div id={@id} class="mt-1 ml-4 text-xs min-w-0">
      <span class="text-gray-600 dark:text-gray-300">Changes</span>
      <div
        :for={{change, index} <- @indexed}
        id={"#{@id}-#{index}"}
        data-change={change.label}
        data-change-op={change.op}
        class="ml-1 break-all text-gray-600 dark:text-gray-300"
      >
        <span class="font-medium">{change.label}</span>
        <%= cond do %>
          <% change.new == nil -> %>
            removed <span :if={change.old} class="font-mono line-through">{change.old}</span>
          <% change.old == nil -> %>
            added <span class="font-mono">{change.new}</span>
          <% true -> %>
            <span class="font-mono line-through">{change.old}</span>
            → <span class="font-mono">{change.new}</span>
        <% end %>
      </div>
    </div>
    """
  end

  # A header map folded under its name and count, unfolding into the
  # monitor's header list (`details_kv_list/1`): a masked value in the
  # monitor's red (`HttpExchangeComponents.masked_value_class/1`), and its
  # copy button. The values come masked (`folded_var/2`). Its one `<.icon>`
  # is the list's copy button, as in the exchange changes beside it.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :headers, :map, required: true
  attr :attrs, :map, default: %{}

  defp step_headers(assigns) do
    ~H"""
    <details
      id={@id}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="mt-1 min-w-0"
      {@attrs}
    >
      <summary class="cursor-pointer select-none font-mono break-all text-gray-600 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white">
        {@name}
        <span class="alternera-pill alternera-pill-gray ml-1 px-1 font-sans">
          Headers
        </span>
        <span class="ml-1 font-sans text-gray-500 dark:text-gray-400">
          {map_size(@headers)} {if map_size(@headers) == 1, do: "header", else: "headers"}
        </span>
      </summary>
      <div class="mt-1 min-w-0">
        <.details_kv_list
          items={@headers}
          id={"#{@id}-headers"}
          label={@name}
          region_label={"#{@name} headers"}
          show_filter_buttons={false}
          value_class_fn={&HttpExchangeComponents.masked_value_class/1}
        />
      </div>
    </details>
    """
  end

  # A text shown inline after its label, folded with "Show more" past
  # `cap` characters (`@inline_cap` unless given): `Plugin.Editor.CappedText`,
  # which a plugin host editor's Try trace shares.
  attr :id, :string, required: true
  attr :label, :string, default: ""
  attr :text, :string, required: true
  attr :attrs, :map, default: %{}
  attr :class, :any, default: nil
  attr :cap, :integer, default: @inline_cap

  defp capped_value(assigns) do
    ~H"""
    <CappedText.capped_text
      id={@id}
      label={@label}
      text={@text}
      cap={@cap}
      attrs={@attrs}
      class={@class}
    />
    """
  end

  # A JSON or XML value folded under its name, kind and size, unfolding into
  # the monitor's body viewer (`BeforeAfterComponents.body_pane/1`):
  # formatted and coloured, cut at the viewer's display cap with a note. No
  # icon of its own (the native marker); the viewer's copy button is the one
  # `<.icon>` it brings, as it does in the exchange changes beside it.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :fold, :map, required: true
  attr :attrs, :map, default: %{}

  defp step_value(assigns) do
    ~H"""
    <details
      id={@id}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="mt-1 min-w-0"
      {@attrs}
    >
      <summary class="cursor-pointer select-none font-mono break-all text-gray-600 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white">
        {@name}
        <span class="alternera-pill alternera-pill-gray ml-1 px-1 font-sans">
          {@fold.kind}
        </span>
        <span class="ml-1 font-sans text-gray-500 dark:text-gray-400">{@fold.size}</span>
      </summary>
      <div class="mt-1 min-w-0">
        <BeforeAfterComponents.body_pane
          id={"#{@id}-body"}
          side={:response}
          caption={@name}
          body={@fold.body}
          content_type={@fold.content_type}
        />
        <p :if={@fold.note} data-cut-note class="mt-1 text-gray-500 dark:text-gray-300">
          {@fold.note}
        </p>
      </div>
    </details>
    """
  end

  defp var_size(text), do: FormatHelpers.format_bytes(byte_size(text))

  # The URLs a summary names (a Request step's `calls`) are shown as the
  # exchange's URL is: masked under the scope the variables are, when one
  # is given (the executions views); the editor's preview masked them
  # already.
  defp shown_urls(summary, nil), do: summary

  defp shown_urls(summary, scope) do
    tenant_id = if is_binary(scope), do: scope
    DataRedactor.map_urls(summary, &DataMasker.shown_url(&1, tenant_id, scope))
  end

  # What a plugin recorded, without empty entries: a body step that skipped
  # nothing records `skipped: []`, which says nothing worth a line.
  defp shown_summary(%{} = summary),
    do: Map.reject(summary, fn {_key, value} -> value in [[], %{}, nil] end)

  defp shown_summary(_summary), do: %{}

  # A Request step's dry run (`Plugins.Request`, the editor's preview)
  # records what it would call and as which client instead of calling:
  # one line, "would call GET https://… as <display name>" (the id when the
  # name is not known).
  defp would_call(%{} = summary, names) do
    case detail(summary, :would_call) do
      call when is_binary(call) ->
        case detail(summary, :as_client_id) do
          id when is_binary(id) -> "would call #{call} as #{Map.get(names, id) || id}"
          _ -> "would call #{call}"
        end

      _ ->
        nil
    end
  end

  defp would_call(_summary, _names), do: nil

  defp without_would_call(%{} = summary) do
    if is_nil(detail(summary, :would_call)),
      do: summary,
      else: Map.drop(summary, [:would_call, :as_client_id, "would_call", "as_client_id"])
  end

  defp without_would_call(summary), do: summary

  # A phase's outcome: a step's response head (`outcome`) or a body phase
  # (`outcome`, or `status` as `summary.body` words it).
  defp phase_outcome(%{} = outcome),
    do: %{
      outcome: to_string(detail(outcome, :outcome) || detail(outcome, :status) || "unknown"),
      error: detail(outcome, :error),
      reason: detail(outcome, :reason)
    }

  defp phase_outcome(_outcome), do: nil

  # What a body phase's plugin recorded (`Pipelines.StepOutcomes` puts it in
  # the entry's `summary`): the skip reason, when the entry has none of its
  # own, and the other entries as `key: value` (a Map step's `items`, a
  # Script step's `time_us`). An empty `skipped` says nothing. The phase's
  # own time (`time_us` on the entry, the step's whole run) is `time`; when
  # it is there, a Script's summary `time_us` (the Lua run alone) is
  # dropped rather than shown as a second number.
  defp body_details(%{} = recorded) do
    time_us = step_time_us(recorded)

    summary =
      case detail(recorded, :summary) do
        %{} = summary -> without_own_time(summary, time_us)
        _ -> %{}
      end

    entries =
      summary
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.reject(fn {key, value} ->
        key in ["reason", "would_call", "as_client_id", "fingerprint", "saved_output", "call"] or
          value in [[], %{}, nil]
      end)
      |> Enum.sort()
      |> Enum.map(fn {key, value} -> {key, body_summary_value(key, value)} end)

    reason = detail(recorded, :reason) || detail(summary, :reason)

    %{
      reason: reason && to_string(reason),
      entries: entries,
      time: phase_time(recorded),
      reductions: step_reductions(recorded),
      outside_beam: step_outside_title(recorded),
      memory: step_memory_of(recorded)
    }
  end

  # The most memory the step's own process reached and the limit it ran
  # under (`memory_peak_bytes`, `memory_limit_bytes`, from
  # `Plugin.Provisional.HeapPeak`), and what it reserved on the held-bytes
  # budget (`memory_factor`, `memory_claim_bytes`, `memory_claim_wait_ms`,
  # `Pipelines.BodyClaim`); nil when there is neither, a step that ran in
  # the exchange's process and reserved nothing.
  defp step_memory_of(%{} = entry) do
    peak = positive(detail(entry, :memory_peak_bytes))
    factor = positive(detail(entry, :memory_factor))

    if peak || factor do
      %{
        peak: peak,
        limit: peak && positive(detail(entry, :memory_limit_bytes)),
        factor: factor,
        claim: factor && positive(detail(entry, :memory_claim_bytes)),
        wait_ms: factor && positive(detail(entry, :memory_claim_wait_ms)),
        largest_record: factor && positive(detail(entry, :largest_record_bytes))
      }
    end
  end

  defp step_memory_of(_entry), do: nil

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_n), do: nil

  # A step entry's own time (`time_us`, `Pipelines.StepOutcomes`), or nil
  # for an entry recorded before steps were timed (or a container).
  defp step_time_us(%{} = entry) do
    case detail(entry, :time_us) do
      us when is_integer(us) -> us
      _ -> nil
    end
  end

  defp step_time_us(_entry), do: nil

  # A step entry's reductions (`Plugin.Provisional.Reductions`), or nil for an entry
  # recorded before steps counted them (or a container).
  defp step_reductions(%{} = entry) do
    case detail(entry, :reductions) do
      n when is_integer(n) -> n
      _ -> nil
    end
  end

  defp step_reductions(_entry), do: nil

  # The `!` mark's title for a step entry whose work ran partly outside the
  # BEAM (`outside_us`, `outside`: `Plugin.Provisional.Reductions.add_outside/2`),
  # nil for one whose reductions are the whole of it.
  defp step_outside_title(%{} = entry) do
    case detail(entry, :outside) do
      [_ | _] = kinds -> OutsideMark.title(:step, detail(entry, :outside_us), kinds)
      _none -> nil
    end
  end

  defp step_outside_title(_entry), do: nil

  defp phase_time(entry) do
    case step_time_us(entry) do
      nil -> nil
      us -> format_time_us(us)
    end
  end

  defp format_time_us(us), do: body_summary_value("time_us", us)

  # A summary without its `time_us` when the entry has its own time: a
  # Script records the Lua run there, the entry the whole step.
  defp without_own_time(%{} = summary, us) when is_integer(us),
    do: Map.drop(summary, [:time_us, "time_us"])

  defp without_own_time(summary, _us), do: summary

  defp step_time_title(phase) do
    case to_string(phase || "") do
      "request" -> "This step's own time on the request head"
      "request_body" -> "This step's own time on the request body"
      "response" -> "This step's own time on the response head"
      "response_body" -> "This step's own time on the response body"
      _ -> "This step's own time"
    end
  end

  attr :memory, :map, default: nil, doc: "`step_memory_of/1`'s peak and limit, or nil"
  attr :phase, :string, default: nil
  attr :class, :string, default: nil

  # A step's peak memory beside its time: `peak 41 MiB (limit 128 MiB)`,
  # never `41 of 128`, which reads as reserved beside `reserved`; the share
  # of its limit in the title; then what it reserved, `reserved 6× 300 MB`,
  # and the time it waited for that, `waited 1.2 s`.
  defp step_memory(assigns) do
    ~H"""
    <span
      :if={@memory && @memory.peak}
      data-step-memory
      title={step_memory_title(@phase, @memory)}
      class={["font-mono text-xs text-gray-500 dark:text-gray-300", @class]}
    >
      peak {FormatHelpers.format_bytes(@memory.peak)}{if @memory.limit,
        do: " (limit #{FormatHelpers.format_bytes(@memory.limit)})"}
    </span>
    <span
      :if={@memory && @memory.factor}
      data-step-reserved
      title={step_reserved_title(@memory)}
      class={["font-mono text-xs text-gray-500 dark:text-gray-300", @class]}
    >
      reserved {reserved_amount(@memory)}{if @memory.largest_record,
        do: ", largest record #{FormatHelpers.format_bytes(@memory.largest_record)}"}{if @memory.wait_ms,
        do: ", waited #{FormatHelpers.format_wait_ms(@memory.wait_ms)}"}
    </span>
    """
  end

  # A Script run per record from a file reserves a fixed amount, beside
  # the largest record it met; any other step a factor of its bodies.
  defp reserved_amount(%{largest_record: n, claim: claim}) when is_integer(n),
    do: FormatHelpers.format_bytes(claim)

  defp reserved_amount(memory),
    do:
      "#{memory.factor}×" <>
        if(memory.claim, do: " #{FormatHelpers.format_bytes(memory.claim)}", else: "")

  defp step_reserved_title(%{largest_record: n} = memory) when is_integer(n) do
    "The proxy reserved a fixed amount from its memory for pipelines: the script ran " <>
      "record by record, reading the body from its file, so it needs room for a few " <>
      "records at a time whatever the body's size; a much larger record reserves its " <>
      "own room while it runs" <>
      if(memory.wait_ms, do: "; it waited in line for that memory", else: "")
  end

  defp step_reserved_title(memory) do
    "The proxy reserved #{memory.factor} times the bytes of the bodies this step reads " <>
      "from its memory for pipelines, its estimate of what the step needs (the factor " <>
      "depends on the plugin and on what the step does)" <>
      if(memory.wait_ms,
        do: "; it waited in line for that memory",
        else: ""
      )
  end

  defp step_memory_title(phase, %{peak: peak, limit: limit}) do
    where =
      case to_string(phase || "") do
        "request" -> " on the request head"
        "request_body" -> " on the request body"
        "response" -> " on the response head"
        "response_body" -> " on the response body"
        _ -> ""
      end

    "The most memory this step's own process reached#{where}" <>
      if(limit,
        do:
          ", #{round(peak * 100 / limit)}% of its limit; past the limit the step is stopped (memory_limit)",
        else: ""
      )
  end

  defp step_reductions_title(phase, reductions) do
    where =
      case to_string(phase || "") do
        "request" -> " on the request head"
        "request_body" -> " on the request body"
        "response" -> " on the response head"
        "response_body" -> " on the response body"
        _ -> ""
      end

    "This step's reductions#{where}: #{FormatHelpers.format_reductions_exact(reductions)} " <>
      "(the BEAM's work counter; a Script's sandbox process included)"
  end

  defp body_summary_value("time_us", us) when is_integer(us), do: format_us(us)

  # A Transform step's skipped body actions: `append (not JSON)`.
  defp body_summary_value("skipped", skipped) when is_list(skipped) do
    Enum.map_join(skipped, ", ", fn
      %{} = entry -> "#{detail(entry, :action)} (#{detail(entry, :reason)})"
      other -> to_string_or_inspect(other)
    end)
  end

  defp body_summary_value(_key, value), do: to_string_or_inspect(value)

  defp to_string_or_inspect(value) when is_binary(value) or is_number(value) or is_atom(value),
    do: to_string(value)

  defp to_string_or_inspect(value), do: inspect(value)

  defp body_label(:request), do: "Request body"
  defp body_label(:response), do: "Response body"

  # A step's badge covers every phase it ran in: failed when any phase
  # failed, applied when any applied, otherwise its request-phase outcome. A
  # response Rewrite step or a Transform step has no request phase (`skipped`
  # there), so its badge comes from the head or body it changed.
  defp step_badge(outcome, phases) do
    outcomes = [outcome | Enum.map(phases, & &1.outcome)]

    cond do
      "failed" in outcomes -> "failed"
      "applied" in outcomes -> "applied"
      "streamed" in outcomes -> "streamed"
      true -> outcome
    end
  end

  defp container_name(type) when type in [:choice, "choice"], do: "Choice"
  defp container_name(type) when type in [:try, "try"], do: "Try"
  defp container_name(type) when type in [:cache, "cache"], do: "Cache"
  defp container_name(type) when type in [:throttle, "throttle"], do: "Throttle"

  defp container_name(type) when type in [:circuit_breaker, "circuit_breaker"],
    do: "Circuit breaker"

  defp container_name(type), do: to_string(type)

  # What a container did, beside its badge: the branch a choice took, the
  # catch that caught a try's error.
  defp container_note("branched", step) do
    case detail(step, :branch) do
      index when is_integer(index) -> named_branch(index, detail(step, :branch_name))
      "otherwise" -> "otherwise"
      nil -> "no branch held"
      other -> to_string(other)
    end
  end

  defp container_note("caught", step) do
    case detail(step, :caught) do
      %{} = caught ->
        index = detail(caught, :catch)
        type = detail(caught, :type)
        label = if is_integer(index), do: "catch #{index + 1}", else: "a catch"
        if type, do: "#{label} caught #{type}", else: label

      _ ->
        nil
    end
  end

  # A cache container: how old the entry it replayed was, why it was
  # bypassed, that a dry run skipped the write (`CacheOutcome.note/2`).
  defp container_note(outcome, step) when outcome in ["hit", "miss", "bypass"],
    do: CacheOutcome.note(outcome, detail(step, :cache) || %{})

  defp container_note(_outcome, _step), do: nil

  # How deep a node sits: the positions in its path after the first.
  defp depth(path) when is_binary(path) do
    path
    |> String.split("/")
    |> Enum.drop(1)
    |> Enum.count(&String.match?(&1, ~r/^\d+$/))
    |> Kernel.-(1)
    |> max(0)
  end

  defp depth(_path), do: 0

  defp section_of(path) when is_binary(path), do: path |> String.split("/") |> List.first()
  defp section_of(_path), do: nil

  # The side a step's outcome names (`side`, the runner's `:request` or
  # `:response`), as text; nil for an older entry without one.
  defp step_side(step) do
    case detail(step, :side) do
      side when side in [:request, :response, "request", "response"] -> to_string(side)
      _none -> nil
    end
  end

  # Literal classes, so Tailwind sees them.
  defp depth_class(0), do: nil
  defp depth_class(1), do: "ml-4"
  defp depth_class(2), do: "ml-8"
  defp depth_class(3), do: "ml-12"
  defp depth_class(_deeper), do: "ml-16"

  defp step_id(step_id) when is_binary(step_id) and step_id != "", do: step_id
  defp step_id(_step_id), do: nil

  defp step_description(descriptions, step_id) when is_binary(step_id),
    do: Map.get(descriptions, step_id)

  defp step_description(_descriptions, _step_id), do: nil

  defp step_plugin_name(nil), do: "Unknown plugin"

  defp step_plugin_name(id) do
    case StepKinds.fetch(to_string(id)) do
      {:ok, plugin} -> StepKinds.meta(plugin).name
      :error -> to_string(id)
    end
  end

  # A streamed step changed the body as it passed.
  @doc """
  The pill colour of a recorded step outcome (`"applied"`, `"branched"`,
  `"failed"`, …), as the executions draw it: `alternera-pill-<colour>`. The pill
  always says the outcome in words too.
  """
  @spec outcome_class(String.t()) :: String.t()
  def outcome_class(outcome)

  def outcome_class(outcome) when outcome in ["applied", "streamed"],
    do: "alternera-pill-green"

  # A Respond step answered the exchange.
  def outcome_class("responded"),
    do: "alternera-pill-teal"

  # A cache container replayed an entry.
  def outcome_class("hit"),
    do: "alternera-pill-green"

  # A container did its work: took a branch, caught an error, ran a call,
  # filled a cache.
  def outcome_class(outcome) when outcome in ["branched", "caught", "called", "miss"],
    do: "alternera-pill-indigo"

  def outcome_class("failed"), do: "alternera-pill-red"

  # A disabled step was turned off on purpose: grey, like `skipped`, not a
  # warning.
  def outcome_class("disabled"),
    do: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300"

  def outcome_class("unavailable"),
    do: "alternera-pill-amber"

  def outcome_class(_outcome),
    do: "alternera-pill-gray"

  # What one step's plugin recorded. A Rewrite step recorded its rewrites
  # before it became a call/3 plugin (`transformations` before the Rewrite
  # plugin existed); it now records its writes as `written` (`step_changes/1`). A
  # Configuration step records its overrides.
  defp render_step_summary(_id, key, details)
       when key in ["rewrites", "transformations"] and is_list(details) do
    assigns = %{details: details, key: key}

    ~H"""
    <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">
      {@key}
    </span>
    <p :if={@details == []} class="text-xs text-gray-500 dark:text-gray-300">none</p>
    <div class="break-all">{render_transformation_list(@details)}</div>
    """
  end

  defp render_step_summary(_id, "overrides", details) when is_map(details) do
    assigns = %{details: Enum.sort_by(details, fn {key, _value} -> to_string(key) end)}

    ~H"""
    <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">overrides</span>
    <div :for={{key, value} <- @details} class="ml-4 font-mono text-xs break-all">
      {key}: {override_text(value)}
    </div>
    """
  end

  # A plugin host step's trace (`PluginHosts.Step`): the steps of the
  # operation the call passed through, one line each, its route, its step
  # id, its label and its time; on a failed step the last is where it
  # failed. A label longer than `@trace_label_cap` (a SQL query, say) shows
  # its start and unfolds whole under the line, the time moved before it.
  defp render_step_summary(id, "trace", steps) when is_list(steps) and steps != [] do
    if Enum.all?(steps, &is_map/1) do
      lines =
        steps
        |> Enum.with_index()
        |> Enum.map(fn {step, index} ->
          label = trace_text(step, "label")

          %{
            index: index,
            route: trace_text(step, "route"),
            step: trace_text(step, "step"),
            label: label,
            long?: CappedText.long?(label, @trace_label_cap),
            ms: trace_value(step, "ms")
          }
        end)

      assigns = %{id: id, lines: lines, cap: @trace_label_cap}

      ~H"""
      <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">trace</span>
      <ol id={@id} class="ml-4 text-xs font-mono text-gray-700 dark:text-gray-300 space-y-0.5">
        <li :for={line <- @lines} id={"#{@id}-#{line.index}"} class="break-all">
          <span class="text-gray-500 dark:text-gray-400">{line.route} ›</span>
          {line.step}
          <span :if={line.label != "" and not line.long?} class="text-gray-500 dark:text-gray-400">
            {line.label}
          </span>
          <span :if={is_integer(line.ms)} class="text-gray-500 dark:text-gray-400">
            · {line.ms} ms
          </span>
          <.capped_value
            :if={line.long?}
            id={"#{@id}-#{line.index}-label"}
            text={line.label}
            cap={@cap}
            class="text-gray-500 dark:text-gray-400"
          />
        </li>
      </ol>
      """
    else
      render_summary_value(id, "trace", steps)
    end
  end

  # A Transform step's skipped body actions, as its body phase words them.
  defp render_step_summary(id, "skipped", skipped) when is_list(skipped),
    do: render_step_summary(id, "skipped", body_summary_value("skipped", skipped))

  defp render_step_summary(id, key, value), do: render_summary_value(id, key, value)

  # A Request or External step's calls (`Plugins.Request`): one line each,
  # its attempt, method, URL, status and time, and the exchange it recorded;
  # with `call_responses`, a toggle under it for the call's response.
  defp render_step_summary(id, "calls", calls, call_responses)
       when is_list(calls) and calls != [] do
    if Enum.all?(calls, &is_map/1),
      do: render_calls(id, calls, call_responses),
      else: render_summary_value(id, "calls", calls)
  end

  defp render_step_summary(id, key, value, _call_responses),
    do: render_step_summary(id, key, value)

  # Any other summary value: text as it is, a map or list as compact JSON,
  # inline when short; a long one folded into the body viewer when it is
  # JSON or XML (`step_value/1`), shown by its start otherwise
  # (`capped_value/1`).
  defp render_summary_value(id, key, value) do
    text = summary_text(value)
    fold = if String.length(text) > @inline_cap, do: fold(text)
    assigns = %{id: id, key: key, text: text, fold: fold}

    ~H"""
    <div class="text-xs text-gray-700 dark:text-gray-300 min-w-0">
      <.step_value :if={@fold} id={@id} name={@key} fold={@fold} />
      <.capped_value :if={!@fold} id={@id} label={"#{@key}: "} text={@text} />
    </div>
    """
  end

  # A trace step's field: recorded summaries come back with string keys,
  # a live one has the host's string keys too.
  @trace_keys %{"route" => :route, "step" => :step, "label" => :label, "ms" => :ms}

  defp trace_value(step, key),
    do: Map.get(step, key) || Map.get(step, Map.fetch!(@trace_keys, key))

  defp trace_text(step, key) do
    case trace_value(step, key) do
      nil -> ""
      value -> to_string(value)
    end
  end

  defp summary_text(value) when is_binary(value), do: value

  defp summary_text(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _reason} -> inspect(value)
    end
  end

  defp summary_text(value), do: to_string_or_inspect(value)

  defp render_calls(id, calls, call_responses) do
    assigns = %{
      id: id,
      call_responses: call_responses,
      calls:
        calls
        |> Enum.with_index()
        |> Enum.map(fn {call, index} -> {call_line(call), index} end)
    }

    ~H"""
    <div id={@id} data-calls class="text-xs text-gray-700 dark:text-gray-300 min-w-0">
      <span class="font-mono">calls:</span>
      <ol class="ml-4 mt-0.5 space-y-0.5">
        <li
          :for={{call, index} <- @calls}
          id={"#{@id}-#{index}"}
          data-call={call.attempt}
          class="font-mono break-all"
        >
          <span
            :if={call.attempt}
            title={"Attempt #{call.attempt}"}
            class="text-gray-500 dark:text-gray-400"
          >
            #{call.attempt}
          </span>
          <span class="font-semibold">{call.method}</span>
          <span>{call.url}</span>
          <span class="text-gray-500 dark:text-gray-400">→</span>
          <span data-call-status>{call.status}</span>
          <span :if={call.time} class="text-gray-500 dark:text-gray-400">{call.time}</span>
          <.link
            :if={call.exchange_id}
            id={"#{@id}-#{index}-exchange"}
            navigate={"/search?exchange_id=#{call.exchange_id}"}
            data-no-expand
            title={"Exchange #{call.exchange_id}"}
            class="font-sans font-medium text-blue-600 hover:underline dark:text-blue-400"
          >
            exchange
          </.link>
          <.live_component
            :if={@call_responses && call.exchange_id}
            module={CallResponse}
            id={"#{@id}-#{index}-response"}
            exchange_id={call.exchange_id}
            actor={@call_responses.actor}
            tenant_id={@call_responses.tenant_id}
          />
        </li>
      </ol>
    </div>
    """
  end

  @doc """
  `step_outcomes/1`'s `call_responses` for the steps of `execution` seen by
  `viewer`: nil without a viewer or a tenant, so the calls are listed
  without the response toggle.
  """
  @spec call_responses(term(), map()) :: %{actor: term(), tenant_id: String.t()} | nil
  def call_responses(nil, _execution), do: nil

  def call_responses(viewer, execution) do
    case Map.get(execution, :tenant_id) do
      nil -> nil
      tenant_id -> %{actor: viewer, tenant_id: to_string(tenant_id)}
    end
  end

  defp call_line(call) do
    time =
      case {detail(call, :time_us), detail(call, :time_ms)} do
        {us, _ms} when is_integer(us) -> format_time_us(us)
        {_us, ms} when is_integer(ms) -> format_ms(ms)
        _no_time -> nil
      end

    %{
      attempt: detail(call, :attempt),
      method: to_string(detail(call, :method) || "?"),
      url: to_string(detail(call, :url) || ""),
      status: if(status = detail(call, :status), do: to_string(status), else: "no response"),
      time: time,
      exchange_id: detail(call, :exchange_id)
    }
  end

  # A Configuration step's redaction lists are lists of names or patterns.
  defp override_text(values) when is_list(values),
    do: Enum.map_join(values, ", ", &override_text/1)

  # `plugin_settings` (a Configuration step's `plugins` key) holds a map of
  # plugin ids to their values: one `id.key = value` per value.
  defp override_text(value) when is_map(value) and not is_struct(value) do
    value
    |> flat_override([])
    |> Enum.map_join(", ", fn {path, leaf} ->
      "#{Enum.join(path, ".")} = #{override_text(leaf)}"
    end)
  end

  defp override_text(value) when is_binary(value) or is_number(value) or is_atom(value),
    do: to_string(value)

  defp override_text(value), do: inspect(value)

  defp flat_override(map, path) when is_map(map) and not is_struct(map) and map != %{} do
    map
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.flat_map(fn {key, value} -> flat_override(value, path ++ [to_string(key)]) end)
  end

  defp flat_override(value, path), do: [{path, value}]

  # The steps of an execution's summary; an execution written before steps
  # existed has none.
  defp execution_steps(execution) do
    case execution_context(execution, :steps) do
      steps when is_list(steps) -> steps
      _ -> []
    end
  end

  # What the body phases did (`summary.body`), or nil.
  defp execution_body(execution) do
    case execution_context(execution, :body) do
      %{} = body when map_size(body) > 0 -> body
      _ -> nil
    end
  end

  defp steps_title(execution, steps) do
    count = "Steps (#{length(steps)})"

    cond do
      loaded?(Map.get(execution, :pipeline)) and is_binary(execution.pipeline.name) ->
        "#{count}: #{execution.pipeline.name}"

      name = DeletedNames.deleted_name(execution) ->
        "#{count}: #{name} (deleted)"

      true ->
        count
    end
  end

  # The steps with a body outcome on each step that asked for a body. The
  # recording keeps the body phases' outcome per pipeline
  # (`summary.body.<side>`); a step that records its own
  # (`ExchangeChanges.step_body_outcome/2`) is left as it is. Otherwise the
  # pipeline's outcome goes to its Transform steps, narrowed to those of the
  # side with an action when the pipeline's current steps still
  # line up with the recorded ones (the recorded step does not name its
  # direction).
  defp steps_with_body_outcomes(execution) do
    steps = execution_steps(execution)
    body = execution_body(execution) || %{}
    definitions = step_definitions(execution)

    Enum.reduce([:request, :response], steps, fn side, steps ->
      outcome = Map.get(body, side) || Map.get(body, Atom.to_string(side))

      cond do
        not is_map(outcome) ->
          steps

        Enum.any?(steps, &ExchangeChanges.step_body_outcome(&1, side)) ->
          steps

        true ->
          Enum.map(steps, fn step ->
            definition = definitions && Map.get(definitions, detail(step, :path))

            if body_step?(step, side, definition),
              do: Map.put(step, :"#{side}_body", outcome),
              else: step
          end)
      end
    end)
  end

  # The pipeline's current nodes by path, `%{path => {side, node}}`
  # (`Flow.flatten_sided/1`; `:either` for the own Implementation steps,
  # which make the response on the request), or nil when the pipeline is
  # not loaded.
  defp step_definitions(execution) do
    if loaded?(Map.get(execution, :pipeline)) do
      execution.pipeline
      |> Flow.flatten_sided()
      |> Map.new(fn
        {node, path, :implementation} -> {path, {:either, node}}
        {node, path, side} -> {path, {side, node}}
      end)
    end
  end

  @body_plugins ~w(transform map script)

  defp body_step?(step, side, definition) when is_map(step) do
    to_string(detail(step, :plugin)) in @body_plugins and
      (definition == nil or body_definition?(definition, side))
  end

  defp body_step?(_step, _side, _definition), do: false

  # A step on that side (On error's and the own Implementation steps take
  # either side): a Transform step with an action, or a Map or Script
  # step (they have no list; the step itself is the body work).
  defp body_definition?({node_side, definition}, side) when is_map(definition) do
    settings = detail(definition, :settings)

    on_side? =
      case node_side do
        :request -> side == :request
        response when response in [:response, :pivot] -> side == :response
        _either_or_on_error -> true
      end

    case is_map(settings) && detail(settings, :actions) do
      list when is_list(list) -> on_side? and list != []
      _ -> on_side?
    end
  end

  defp body_definition?(_definition, _side), do: true

  # The evaluation-only slice of the engine window, recorded alongside the
  # transformations. Absent on executions written before the breakdown
  # existed, and the map may come back from JSONB with string keys.
  defp execution_evaluation_time_us(execution) do
    case execution_context(execution, :evaluation_time_us) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  # The cascade's reductions: every execution's that has them, nil when
  # none does.
  defp cascade_reductions(executions) do
    case executions |> Enum.map(&execution_reductions/1) |> Enum.reject(&is_nil/1) do
      [] -> nil
      counts -> Enum.sum(counts)
    end
  end

  # The mark's title for an execution whose steps ran work outside the BEAM
  # (`PipelineExecution.outside_us`, `outside_kinds`), nil otherwise.
  defp execution_outside_title(execution) do
    case Map.get(execution, :outside_kinds) do
      [_ | _] = kinds -> OutsideMark.title(:steps, Map.get(execution, :outside_us), kinds)
      _none -> nil
    end
  end

  # The cascade's alike: every execution's outside work, summed.
  defp cascade_outside_title(executions) do
    case Enum.filter(executions, &match?([_ | _], Map.get(&1, :outside_kinds))) do
      [] ->
        nil

      outside ->
        us = outside |> Enum.map(&(Map.get(&1, :outside_us) || 0)) |> Enum.sum()
        kinds = outside |> Enum.flat_map(& &1.outside_kinds) |> Enum.uniq() |> Enum.sort()
        OutsideMark.title(:steps, us, kinds)
    end
  end

  # The steps' reductions (`PipelineExecution.reductions`); nil on a row
  # written before steps counted them.
  defp execution_reductions(execution) do
    case Map.get(execution, :reductions) do
      n when is_integer(n) -> n
      _ -> nil
    end
  end

  # Compiled vs interpreted for this execution. Same colour language as the
  # monitor's Pipelines badge (green = compiled, blue = interpreted) so the two
  # views read alike. nil for rows recorded before the mode was captured.
  defp execution_evaluation_mode(execution) do
    case execution_context(execution, :evaluation_mode) do
      mode when mode in [:compiled, "compiled"] -> :compiled
      mode when mode in [:interpreted, "interpreted"] -> :interpreted
      _ -> nil
    end
  end

  # How the exchange indexed its bodies (`StepOutcomes.record_body_index/2`):
  # `[{"Request", setting, built}, ...]`, nil on an execution recorded
  # before it was.
  defp execution_body_index(execution) do
    case execution_context(execution, :body_index) do
      %{} = sides when map_size(sides) > 0 ->
        for side <- ["request", "response"],
            %{} = entry <- [Map.get(sides, side) || Map.get(sides, String.to_existing_atom(side))],
            do:
              {String.capitalize(side), index_field(entry, :setting), index_field(entry, :built)}

      _ ->
        nil
    end
  end

  defp index_field(entry, key), do: Map.get(entry, key) || Map.get(entry, Atom.to_string(key))

  attr :sides, :list, required: true

  defp body_index_sides(assigns) do
    ~H"""
    <span class="inline-flex flex-wrap items-center gap-x-3 gap-y-1 text-sm">
      <span :for={{side, setting, built} <- @sides} class="whitespace-nowrap">
        <span class="text-gray-500 dark:text-gray-400">{side}</span>
        <span class="text-gray-900 dark:text-white">{index_setting_label(setting)}</span>
        <span class="text-gray-600 dark:text-gray-300">· {index_built_label(built)}</span>
      </span>
    </span>
    """
  end

  defp index_setting_label("always"), do: "Always"
  defp index_setting_label("off"), do: "Off"
  defp index_setting_label(_auto), do: "Auto"

  defp index_built_label("json"), do: "indexed"
  defp index_built_label("not_json"), do: "scanned, not JSON"
  defp index_built_label("no_body_steps"), do: "no body steps"
  defp index_built_label("skipped"), do: "body steps skipped"
  defp index_built_label("no_body"), do: "no body"
  defp index_built_label(_none), do: "not indexed"

  defp execution_compiled_version(execution) do
    case execution_context(execution, :compiled_pipelines_version) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  # The saved state that ran, in either mode; nil on an execution recorded
  # before revisions, or by a compiled version compiled before them.
  defp execution_revision(execution) do
    case Map.get(execution, :pipeline_revision) do
      revision when is_integer(revision) and revision > 0 -> revision
      _ -> nil
    end
  end

  # Per-request context the engine records alongside the transformations.
  # JSONB round-trips atom keys to strings, so accept both.
  defp execution_context(execution, key) do
    case Map.get(execution, :summary) do
      %{} = applied -> Map.get(applied, key) || Map.get(applied, to_string(key))
      _ -> nil
    end
  end

  # A taken branch by its place and, when it has one, its name (its
  # description, else its id; the first line, cut at 60 characters).
  defp named_branch(index, name) when is_binary(name) and name != "" do
    line = name |> String.split("\n", parts: 2) |> hd() |> String.trim()

    line =
      if String.length(line) > 60, do: String.slice(line, 0, 59) <> "…", else: line

    "branch #{index + 1} · #{line}"
  end

  defp named_branch(index, _name), do: "branch #{index + 1}"
end
