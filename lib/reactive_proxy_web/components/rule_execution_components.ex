defmodule ReactiveProxyWeb.Components.RuleExecutionComponents do
  @moduledoc """
  Components for displaying routing rule executions.
  Used by the Executions tab on the Routing Rules page.
  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]
  import ReactiveProxyWeb.ReactiveCoreComponents, only: [reactive_pagination: 1]
  import ReactiveProxyWeb.ReactiveButton
  import ReactiveProxyWeb.Components.ExecutionModeBadge
  import ReactiveProxyWeb.Components.ReactiveDetailsView
  import ReactiveProxyWeb.Components.ReactiveExpandableTable
  import ReactiveProxyWeb.Components.HttpExchangeComponents, only: [method_badge: 1]
  import ReactiveProxyWeb.Components.RewrittenBodyComponents, only: [body_before_after: 1]
  import ReactiveProxyWeb.CoreComponents, only: [format_integer: 1]
  import ReactiveProxyWeb.Filters.ReactiveFilterTextInput
  import ReactiveProxyWeb.Filters.ReactiveFilterSelect

  alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers

  # Helper to check if an Ash relationship is loaded
  defp loaded?(%Ash.NotLoaded{}), do: false
  defp loaded?(nil), do: false
  defp loaded?(_), do: true

  @doc """
  Renders a table of routing rule executions with filters and pagination.
  """
  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :tenant_id, :string, default: nil
  attr :time_range, :any, default: 60
  attr :date_from, :string, default: ""
  attr :date_to, :string, default: ""
  attr :page, :integer, default: 1
  attr :per_page, :integer, default: 20
  attr :has_next_page, :boolean, default: false
  attr :new_rules_count, :integer, default: 0
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :rules_filters, :map, default: %{}
  attr :rules_active_filter_count, :integer, default: 0
  attr :return_to, :string, default: nil
  attr :filters_collapsed, :boolean, default: false
  attr :filter_errors, :map, default: %{}
  attr :target, :any, default: nil
  attr :loading, :boolean, default: false
  attr :scan_capped_from, :any, default: nil
  attr :scan_cap_limit, :any, default: nil

  attr :body_views, :map,
    default: %{},
    doc:
      "Per execution id, the exchange loaded for the body before / after the rules (`{:ok, exchange}`, `:gone` or `:error`). Re-inserting the row in the stream is what shows a change."

  attr :expanded_rows, :any,
    default: nil,
    doc:
      "MapSet of expanded row ids. Passing it switches the table to server-driven expansion, which is what lets an expanded row survive a re-render (the client-side hook cannot)."

  def rule_executions_table(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Filter Panel --%>
      <div class={[
        "bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg transition-all",
        if(@filters_collapsed, do: "px-3 py-1.5", else: "p-4")
      ]}>
        <%!-- Persistent chevron+label button (chevron rotates smoothly) --%>
        <div class={[
          "flex items-center gap-2",
          !@filters_collapsed && "mb-4"
        ]}>
          <button
            type="button"
            phx-click="toggle_filters"
            phx-target={@target}
            data-palette-section="Actions"
            class="flex flex-1 items-center gap-1.5 min-w-0 text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
            aria-label={if @filters_collapsed, do: "Expand filters", else: "Collapse filters"}
            aria-expanded={to_string(!@filters_collapsed)}
          >
            <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-300">
              <.icon
                name="hero-chevron-right"
                class={
                  "delayed-spin w-4 h-4 transition-transform duration-150 " <>
                    if(@filters_collapsed, do: "", else: "rotate-90")
                }
              />
            </div>
            <h3
              :if={@filters_collapsed}
              class="text-sm font-semibold text-gray-900 dark:text-white"
            >
              Filters
            </h3>
            <span
              :if={@filters_collapsed && @rules_active_filter_count > 0}
              class="px-2 py-0.5 text-xs bg-blue-600 text-white rounded-full"
            >
              {@rules_active_filter_count}
            </span>
            <span :if={@filters_collapsed} class="text-sm text-gray-500 dark:text-gray-300">
              <%= if @loading do %>
                Loading...
              <% else %>
                Rule executions
              <% end %>
            </span>
            <p
              :if={!@filters_collapsed}
              class="flex-1 text-sm text-gray-600 dark:text-gray-300"
            >
              Filter applied routing rules
            </p>
          </button>
          <button
            :if={@filters_collapsed}
            type="button"
            phx-click="clear_rules_filters"
            phx-target={@target}
            disabled={@rules_active_filter_count == 0}
            class={[
              "p-1.5 rounded transition-colors",
              if(@rules_active_filter_count > 0,
                do:
                  "text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700",
                else: "text-gray-300 dark:text-gray-600 cursor-not-allowed"
              )
            ]}
            title="Clear all filters"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
          <button
            :if={@filters_collapsed}
            type="button"
            phx-click="toggle_pause"
            phx-target={@target}
            class={"p-1.5 rounded transition-colors " <> if(@paused, do: "text-amber-600 hover:text-amber-700 dark:text-amber-400 dark:hover:text-amber-300 hover:bg-amber-100 dark:hover:bg-amber-900/30", else: "text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700")}
            title={if @paused, do: "Resume", else: "Pause"}
          >
            <%= if @paused do %>
              <.icon name="hero-play" class="w-4 h-4" />
            <% else %>
              <.icon name="hero-pause" class="w-4 h-4" />
            <% end %>
          </button>
          <button
            :if={@filters_collapsed}
            type="button"
            phx-click="refresh"
            phx-target={@target}
            disabled={map_size(@filter_errors) > 0}
            title={
              if(map_size(@filter_errors) > 0, do: "Fix validation errors first", else: "Refresh")
            }
            class={[
              "p-1.5 rounded transition-colors",
              if(map_size(@filter_errors) > 0,
                do: "text-gray-300 dark:text-gray-600 cursor-not-allowed",
                else:
                  "text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 hover:bg-blue-100 dark:hover:bg-blue-900/30"
              )
            ]}
          >
            <.icon name="hero-arrow-path" class={["w-4 h-4", @loading && "animate-spin"]} />
          </button>
        </div>

        <%!-- A plain <form>, not <.form>: without an action `form/1` renders only
             its attributes, fused into one dynamic that is re-sent whenever
             anything inside the form changes. --%>
        <form
          :if={!@filters_collapsed}
          phx-change="update_rules_filters"
          phx-debounce="300"
          phx-target={@target}
          id="rule-executions-filter-form"
        >
          <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-6 gap-4">
            <%!-- Rule Name Search --%>
            <.reactive_filter_text_input
              label="Rule Name"
              name="rules_filters[rule_name]"
              value={Map.get(assigns, :rules_filters, %{}) |> Map.get("rule_name", "")}
              placeholder="rule1|rule2"
            />

            <%!-- Host Filter --%>
            <.reactive_filter_text_input
              label="Host"
              name="rules_filters[host]"
              value={Map.get(assigns, :rules_filters, %{}) |> Map.get("host", "")}
              placeholder="google|api"
            />

            <%!-- Path Search --%>
            <.reactive_filter_text_input
              label="Path"
              name="rules_filters[path]"
              value={Map.get(assigns, :rules_filters, %{}) |> Map.get("path", "")}
              placeholder="/api|/users"
            />

            <%!-- Exchange ID Filter --%>
            <.reactive_filter_text_input
              label="Exchange ID"
              name="rules_filters[exchange_id]"
              value={Map.get(assigns, :rules_filters, %{}) |> Map.get("exchange_id", "")}
              placeholder="UUID..."
            />

            <%!-- Status Filter --%>
            <.reactive_filter_select
              label="Status"
              name="rules_filters[status]"
              value={Map.get(assigns, :rules_filters, %{}) |> Map.get("status", "all")}
              default="all"
              options={[
                {"All", "all"},
                {"Success", "success"},
                {"Error", "error"}
              ]}
            />

            <%!-- Time Range --%>
            <.reactive_filter_select
              label="Time Range"
              name="time_range"
              value={
                if @time_range == :custom or @time_range == "custom",
                  do: "custom",
                  else: to_string(@time_range)
              }
              default="60"
              options={FilterHelpers.time_range_options()}
              phx-change="change_rules_time_range"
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
                name="rules_date_from"
                value={@date_from}
                phx-change="change_rules_date_range"
                phx-target={@target}
                class={[
                  "w-full px-3 py-2 text-sm border rounded-md focus:outline-none focus:ring-2 dark:bg-gray-700 dark:text-white",
                  if(Map.get(@filter_errors, :date_from),
                    do: "border-red-500 focus:ring-red-500 dark:border-red-500",
                    else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
                  )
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
                name="rules_date_to"
                value={@date_to}
                phx-change="change_rules_date_range"
                phx-target={@target}
                class={[
                  "w-full px-3 py-2 text-sm border rounded-md focus:outline-none focus:ring-2 dark:bg-gray-700 dark:text-white",
                  if(Map.get(@filter_errors, :date_to),
                    do: "border-red-500 focus:ring-red-500 dark:border-red-500",
                    else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
                  )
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
                Rule executions
              <% end %>
            </div>
            <div class="flex items-center gap-2">
              <span
                :if={Map.get(assigns, :rules_active_filter_count, 0) > 0}
                class="px-2 py-1 text-xs bg-blue-600 text-white rounded-full whitespace-nowrap"
              >
                {Map.get(assigns, :rules_active_filter_count, 0)} active {if Map.get(
                                                                               assigns,
                                                                               :rules_active_filter_count,
                                                                               0
                                                                             ) == 1,
                                                                             do: "filter",
                                                                             else: "filters"}
              </span>
              <button
                type="button"
                phx-click="clear_rules_filters"
                phx-target={@target}
                disabled={Map.get(assigns, :rules_active_filter_count, 0) == 0}
                aria-label="Clear Filters"
                class={[
                  "inline-flex items-center justify-center min-w-[90px] px-3 py-2 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-gray-500 whitespace-nowrap",
                  if(Map.get(assigns, :rules_active_filter_count, 0) > 0,
                    do: "bg-gray-600 text-white hover:bg-gray-700",
                    else:
                      "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed"
                  )
                ]}
              >
                <.icon name="hero-x-mark" class="w-4 h-4 sm:mr-1" />
                <span class="hidden sm:inline">
                  Clear
                </span>
              </button>
              <span
                :if={Map.get(assigns, :paused, false) && Map.get(assigns, :pending_updates, 0) > 0}
                class="px-2 py-1 text-xs bg-amber-700 text-white rounded-full animate-pulse whitespace-nowrap"
              >
                {Map.get(assigns, :pending_updates, 0)} pending
              </span>
              <button
                type="button"
                phx-click="toggle_pause"
                phx-target={@target}
                phx-disable-with="Processing..."
                class={"inline-flex items-center justify-center min-w-[90px] px-3 py-2 text-sm text-white rounded-md whitespace-nowrap focus:outline-none focus:ring-2 " <> if(Map.get(assigns, :paused, false), do: "bg-amber-700 hover:bg-amber-800 focus:ring-amber-500", else: "bg-gray-600 hover:bg-gray-700 focus:ring-gray-500")}
              >
                <%= if Map.get(assigns, :paused, false) do %>
                  <.icon name="hero-play" class="w-4 h-4 sm:mr-1" />
                  <span class="hidden sm:inline">
                    Resume
                  </span>
                <% else %>
                  <.icon name="hero-pause" class="w-4 h-4 sm:mr-1" />
                  <span class="hidden sm:inline">
                    Pause
                  </span>
                <% end %>
              </button>
              <button
                type="button"
                id="rule-executions-refresh"
                phx-click="refresh"
                phx-target={@target}
                disabled={map_size(@filter_errors) > 0}
                title={
                  if(map_size(@filter_errors) > 0,
                    do: "Fix validation errors first",
                    else: "Refresh"
                  )
                }
                class={[
                  "inline-flex items-center justify-center min-w-[90px] px-3 py-2 text-sm rounded-md focus:outline-none focus:ring-2 whitespace-nowrap phx-click-loading:opacity-75",
                  if(map_size(@filter_errors) > 0,
                    do:
                      "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                    else: "bg-blue-600 text-white hover:bg-blue-700 focus:ring-blue-500"
                  )
                ]}
              >
                <.icon
                  name="hero-arrow-path"
                  class={["w-4 h-4 sm:mr-1", @loading && "animate-spin"]}
                />
                <span class="hidden sm:inline">Refresh</span>
              </button>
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
          (from {ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap.format_scan_cap_time(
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

      <%!-- Rules Table --%>
      <.reactive_expandable_table
        id="rule-executions-stream"
        expanded_ids={@expanded_rows}
        expand_event="toggle_expand"
        expand_target={@target}
        rows={@stream}
        row_id={fn execution -> execution.id end}
        empty_message="No routing rule executions to display"
        timezone={@timezone}
      >
        <:col label="Timestamp" class="hidden sm:block w-60" type="datetime" field={:inserted_at}>
        </:col>
        <:col :let={execution} label="Rule">
          <div class="truncate">
            <span class="font-medium" title={get_rule_name(execution)}>
              {get_rule_name(execution)}
            </span>
          </div>
        </:col>
        <:col :let={execution} label="Host" class="hidden lg:block w-48">
          <div class="truncate font-mono">
            {get_host_from_url(execution.original_url)}
          </div>
        </:col>
        <:col :let={execution} label="Method" class="hidden sm:block w-24">
          <.method_badge method={execution.method || "GET"} />
        </:col>
        <:col :let={execution} label="Path" class="hidden lg:block">
          <div class="truncate font-mono" title={get_path_from_url(execution.original_url)}>
            {get_path_from_url(execution.original_url)}
          </div>
        </:col>
        <:col :let={execution} label="Status" class="w-32">
          <span
            :if={execution.success}
            class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200"
          >
            <.icon name="hero-check-circle" class="w-3 h-3 mr-1" /> Success
          </span>
          <span
            :if={!execution.success}
            class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
            title={execution.error_message}
          >
            <.icon name="hero-x-circle" class="w-3 h-3 mr-1" /> Failed
          </span>
        </:col>
        <:col :let={execution} label="Mode" class="hidden lg:block w-40">
          <.execution_mode_badge
            mode={execution_evaluation_mode(execution)}
            version={execution_compiled_version(execution)}
            subject="rule"
          />
        </:col>
        <%!-- "Engine time", not "Duration": this is the whole cascade's engine
             window, written identically to every row of a multi-rule cascade,
             so an unqualified label reads as a per-rule cost repeated three
             times. The detail view calls it "Total Rule Engine Time". --%>
        <:col :let={execution} label="Engine time" class="hidden md:block w-32">
          <span :if={execution.execution_time_us}>
            {FormatHelpers.format_duration_us(execution.execution_time_us)}
          </span>
          <span :if={!execution.execution_time_us} class="text-gray-400">-</span>
        </:col>
        <:expanded :let={execution}>
          <.rule_execution_details
            execution={execution}
            timezone={@timezone}
            return_to={@return_to}
            tenant_id={@tenant_id}
            body_view={Map.get(@body_views, to_string(execution.id))}
            body_view_target={@target}
          />
        </:expanded>
      </.reactive_expandable_table>

      <%!-- New Rules Notification --%>
      <div
        :if={@page != 1 && Map.get(assigns, :new_rules_count, 0) > 0}
        class="bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-lg p-4 mb-4 flex items-center justify-between"
      >
        <div class="flex items-center gap-3">
          <.icon name="hero-information-circle" class="w-5 h-5 text-blue-600 dark:text-blue-400" />
          <div>
            <p class="text-sm font-medium text-blue-900 dark:text-blue-100">
              {Map.get(assigns, :new_rules_count, 0)} new {if Map.get(assigns, :new_rules_count, 0) ==
                                                                1,
                                                              do: "rule execution",
                                                              else: "rule executions"}
            </p>
            <p class="text-xs text-blue-700 dark:text-blue-300">
              New rule executions are only shown on page 1
            </p>
          </div>
        </div>
        <.reactive_button
          variant="outline"
          size="sm"
          phx-click="rules_page_change"
          phx-target={@target}
          phx-value-page="1"
        >
          Go to Page 1
        </.reactive_button>
      </div>

      <%!-- Pagination Controls --%>
      <.reactive_pagination
        current_page={@page}
        has_next_page={@has_next_page}
        per_page={@per_page}
        page_event="rules_page_change"
        target={@target}
      />
    </div>
    """
  end

  @doc """
  Renders the expanded detail view for a single rule execution.

  Shared by the Executions tab on the Routing Rules page (expanded table rows)
  and the rule-executions modal opened from an HTTP exchange's details.
  """
  attr :execution, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :return_to, :string, default: nil

  attr :show_action_buttons, :boolean,
    default: true,
    doc:
      "View Exchange / Edit Rule action row. Hidden in the rule-executions modal, which is opened FROM the exchange and whose footer carries its own Edit Rule action"

  attr :tenant_id, :string,
    default: nil,
    doc: "masking scope of the body before / after the rules"

  attr :body_view, :any,
    default: nil,
    doc:
      "The exchange loaded for the body before / after the rules: `{:ok, exchange}`, `:gone`, `:error`, or nil while not loaded"

  attr :body_view_target, :any,
    default: nil,
    doc:
      "phx-target handling `toggle_body_views`. Without one the body transformation shows its outcome only, no Show bodies button"

  def rule_execution_details(assigns) do
    ~H"""
    <div>
      <.details_grid>
        <%!-- Left Column: URL Transformation --%>
        <.details_section title="URL Transformation">
          <.details_field
            label="Original URL"
            value={@execution.original_url}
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
            copy_value={@execution.transformed_url}
          >
            <code class={[
              "text-sm break-all",
              if(@execution.transformed_url != @execution.original_url,
                do: "text-blue-600 dark:text-blue-400",
                else: "text-gray-500 dark:text-gray-300 italic"
              )
            ]}>
              {if @execution.transformed_url != @execution.original_url,
                do: @execution.transformed_url,
                else: "No URL transformation"}
            </code>
          </.details_field>

          <.details_collapsible
            :if={
              @execution.transformations_applied &&
                map_size(@execution.transformations_applied) > 0
            }
            title={"Transformations Applied (#{map_size(@execution.transformations_applied)})"}
            id={"transformations-#{@execution.id}"}
          >
            <div class="divide-y divide-gray-200 dark:divide-gray-700">
              <%= for {type, details} <- @execution.transformations_applied do %>
                <div class="py-2 first:pt-0 last:pb-0">
                  <%= if type in ["body", :body] and is_map(details) do %>
                    <.body_transformation
                      execution={@execution}
                      details={details}
                      tenant_id={@tenant_id}
                      body_view={@body_view}
                      target={@body_view_target}
                    />
                  <% else %>
                    {render_transformation(type, details)}
                  <% end %>
                </div>
              <% end %>
            </div>
          </.details_collapsible>
        </.details_section>

        <%!-- Right Column: Execution Info & Rule --%>
        <.details_section title="Execution Details">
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

          <%!-- The two timings get their own fields: the total is the whole
                engine window (and matches the monitor's Rules badge for this
                exchange); the evaluation time is the matching+transformation
                slice of it. Executions recorded before the breakdown existed
                only have the total. --%>
          <.details_field :if={execution_evaluation_mode(@execution)} label="Evaluation Mode">
            <div class="flex items-center gap-2">
              <.execution_mode_badge
                mode={execution_evaluation_mode(@execution)}
                version={execution_compiled_version(@execution)}
                subject="rule"
              />
            </div>
          </.details_field>

          <.details_field
            label="Total Rule Engine Time"
            value={FormatHelpers.format_duration_us(@execution.execution_time_us)}
          />

          <.details_field
            :if={execution_evaluation_time_us(@execution)}
            label="Rule Evaluation Time"
            value={FormatHelpers.format_duration_us(execution_evaluation_time_us(@execution))}
          />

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

          <.details_field
            :if={loaded?(@execution.routing_rule)}
            label="Priority"
            value={to_string(@execution.routing_rule.priority)}
          />

          <.details_field :if={loaded?(@execution.routing_rule)} label="Rule Name">
            <.link
              navigate={
                build_edit_link("/routing-rules/#{@execution.routing_rule.id}/edit", @return_to)
              }
              data-return-to-current
              class="text-sm font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
              data-no-expand
            >
              {@execution.routing_rule.name}
            </.link>
          </.details_field>

          <.details_field
            :if={loaded?(@execution.routing_rule) && @execution.routing_rule.description}
            label="Rule Description"
            value={@execution.routing_rule.description}
          />

          <%!-- Error Message --%>
          <div
            :if={@execution.error_message}
            class="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded-lg p-4"
          >
            <div class="flex">
              <.icon
                name="hero-exclamation-triangle"
                class="w-5 h-5 text-red-600 dark:text-red-400 mt-0.5"
              />
              <div class="ml-3">
                <h3 class="text-sm font-medium text-red-800 dark:text-red-200">
                  Execution Error
                </h3>
                <div class="mt-1 text-sm text-red-700 dark:text-red-300">
                  {@execution.error_message}
                </div>
              </div>
            </div>
          </div>
        </.details_section>
      </.details_grid>

      <div
        :if={@show_action_buttons && (loaded?(@execution.routing_rule) || @execution.exchange_id)}
        class="mt-4 pt-4 border-t border-gray-200 dark:border-gray-700 flex items-center gap-3"
      >
        <.link
          :if={@execution.exchange_id}
          navigate={"/search?exchange_id=#{@execution.exchange_id}"}
          data-no-expand
          class="inline-flex items-center px-3 py-2 text-sm font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300 border border-blue-300 dark:border-blue-600 rounded-md hover:bg-blue-50 dark:hover:bg-blue-900/20"
        >
          <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4 mr-2" /> View Exchange
        </.link>
        <.link
          :if={loaded?(@execution.routing_rule)}
          navigate={build_edit_link("/routing-rules/#{@execution.routing_rule.id}/edit", @return_to)}
          data-return-to-current
          data-no-expand
          class="inline-flex items-center px-3 py-2 text-sm font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300 border border-blue-300 dark:border-blue-600 rounded-md hover:bg-blue-50 dark:hover:bg-blue-900/20"
        >
          <.icon name="hero-pencil" class="w-4 h-4 mr-2" /> Edit Rule
        </.link>
      </div>
    </div>
    """
  end

  # Helper functions

  defp get_rule_name(execution) do
    cond do
      loaded?(Map.get(execution, :routing_rule)) &&
        is_binary(execution.routing_rule.name) &&
          execution.routing_rule.name != "" ->
        execution.routing_rule.name

      is_binary(Map.get(execution, :routing_rule_id)) ->
        "Rule #{String.slice(execution.routing_rule_id, 0, 8)}..."

      true ->
        "Unknown Rule"
    end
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

  # What a rule's body transformations did on each side
  # (`Streaming.BodyRewrite.record_outcome/3`): applied, unchanged or skipped,
  # why, and the actions that were skipped. The side and detail keys are
  # strings after the JSONB round trip and atoms on a live broadcast.
  # With an exchange to read, a button loads it on demand and shows the body
  # before and after the rules on each side.
  attr :execution, :map, required: true
  attr :details, :map, required: true
  attr :tenant_id, :string, default: nil
  attr :body_view, :any, default: nil
  attr :target, :any, default: nil

  defp body_transformation(assigns) do
    sides =
      for side <- [:request, :response],
          outcome = side_outcome(assigns.details, side),
          outcome != nil,
          do: {side, outcome}

    assigns =
      assigns
      |> assign(:sides, sides)
      |> assign(:dom_id, "body-transformation-#{assigns.execution.id}")
      |> assign(:exchange_id, Map.get(assigns.execution, :exchange_id))

    ~H"""
    <div id={@dom_id}>
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">body</span>
        <button
          :if={@target && @exchange_id}
          type="button"
          id={"#{@dom_id}-toggle"}
          phx-click="toggle_body_views"
          phx-value-id={@execution.id}
          phx-target={@target}
          aria-expanded={to_string(@body_view != nil)}
          class="text-xs text-blue-600 dark:text-blue-400 hover:underline"
        >
          {if @body_view, do: "Hide bodies", else: "Show before and after"}
        </button>
      </div>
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
          <.body_view_pair
            :if={@body_view}
            body_view={@body_view}
            side={side}
            tenant_id={@tenant_id}
            id={"#{@dom_id}-#{side}-bodies"}
          />
        </div>
      </div>
    </div>
    """
  end

  attr :body_view, :any, required: true
  attr :side, :atom, required: true
  attr :tenant_id, :string, default: nil
  attr :id, :string, required: true

  defp body_view_pair(assigns) do
    ~H"""
    <%= case @body_view do %>
      <% {:ok, exchange} -> %>
        <.body_before_after exchange={exchange} side={@side} tenant_id={@tenant_id} id={@id} />
      <% :gone -> %>
        <p id={@id} class="text-xs text-gray-500 dark:text-gray-300 italic">
          The exchange is no longer stored; its bodies were removed with it.
        </p>
      <% _error -> %>
        <p id={@id} class="text-xs text-red-600 dark:text-red-400">
          The exchange could not be loaded.
        </p>
    <% end %>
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

  defp body_status_class("applied"), do: "text-green-700 dark:text-green-400"
  defp body_status_class("skipped"), do: "text-amber-700 dark:text-amber-400"
  defp body_status_class(_unchanged), do: "text-gray-600 dark:text-gray-300"

  defp render_transformation("transformations", details) do
    render_transformation_list(details)
  end

  # Configuration overrides the rule contributed to the request
  # (`RoutingRules.Overrides.contributions/1`), or carried while the
  # `rule_overrides` feature was not licensed. The type and the detail keys
  # arrive as strings after the JSONB round trip and as atoms on a live
  # broadcast (the Executions tab falls back to the broadcast row when the
  # re-read of the just-written row lags); both render.
  defp render_transformation(type, details)
       when type in ["overrides", "overrides_unlicensed", :overrides, :overrides_unlicensed] and
              is_map(details) do
    assigns = %{
      label:
        if(type in ["overrides", :overrides],
          do: "Overrides applied",
          else: "Overrides not licensed"
        ),
      details: Enum.sort_by(details, fn {key, _value} -> to_string(key) end)
    }

    ~H"""
    <div>
      <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">{@label}</span>
      <div class="mt-1 space-y-1 text-sm">
        <div :for={{key, value} <- @details} class="ml-4 font-mono text-xs">
          {key}: {value}
        </div>
      </div>
    </div>
    """
  end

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

  defp render_transformation(type, details) do
    assigns = %{type: type, details: details}

    ~H"""
    <div>
      <span class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase">{@type}</span>
      <div class="mt-1 font-mono text-xs text-gray-700 dark:text-gray-300">
        {inspect(@details)}
      </div>
    </div>
    """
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

  defp render_transformation_list(details) do
    assigns = %{details: details}

    ~H"""
    <div class="font-mono text-xs text-gray-700 dark:text-gray-300">
      {inspect(@details)}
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

  # The evaluation-only slice of the engine window, recorded alongside the
  # transformations. Absent on executions written before the breakdown
  # existed, and the map may come back from JSONB with string keys.
  defp execution_evaluation_time_us(execution) do
    case execution_context(execution, :evaluation_time_us) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  # Compiled vs interpreted for this execution. Same colour language as the
  # monitor's Rules badge (green = compiled, blue = interpreted) so the two
  # views read alike. nil for rows recorded before the mode was captured.
  defp execution_evaluation_mode(execution) do
    case execution_context(execution, :evaluation_mode) do
      mode when mode in [:compiled, "compiled"] -> :compiled
      mode when mode in [:interpreted, "interpreted"] -> :interpreted
      _ -> nil
    end
  end

  defp execution_compiled_version(execution) do
    case execution_context(execution, :compiled_rules_version) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  # Per-request context the engine records alongside the transformations.
  # JSONB round-trips atom keys to strings, so accept both.
  defp execution_context(execution, key) do
    case Map.get(execution, :transformations_applied) do
      %{} = applied -> Map.get(applied, key) || Map.get(applied, to_string(key))
      _ -> nil
    end
  end

  defp build_edit_link(base_path, nil), do: base_path

  defp build_edit_link(base_path, return_to) when is_binary(return_to) do
    "#{base_path}?return_to=#{URI.encode_www_form(return_to)}"
  end

  defp build_edit_link(base_path, _), do: base_path
end
